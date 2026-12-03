;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Firefox's Marionette is a TCP port that speaks length-prefixed JSON,
;;; and a TCP port is what Guile on this computer does not have.  So the
;;; socket is the Rust host's and the protocol is this file's, exactly as
;;; Chrome's DevTools protocol is.
;;;
;;; A message is `<123:{"id":1,...}>': the number of bytes and then the
;;; message, which is why the length is the byte length and not the
;;; character count -- a page's title can hold a letter of two bytes, and
;;; a message measured in characters would be a message Firefox read as
;;; the next message's number.
;;;
;;; Marionette answers the browser's own commands -- navigate, back,
;;; refresh -- rather than a debugger's, which is why this driver is
;;; shorter than Chrome's: there is no target to make and no event to
;;; drop, only a question and its answer.

;;; Code:

(define-module (navigisto engines gecko)
  #:use-module ((ice-9 iconv) #:select (string->bytevector))
  ;; `string->bytevector' is in `(ice-9 iconv)' rather than in `(guile)',
  ;; and the message's length is measured in its bytes.
  #:use-module (ice-9 format)
  #:use-module (navigisto engine)
  #:use-module (navigisto engines protocol)
  #:use-module (navigisto json)
  #:use-module (navigisto wire)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (make-gecko-engine
            gecko-message
            gecko-payload
            gecko-reply
            gecko-result
            gecko-call
            gecko-connect
            gecko-page))

;; Marionette protocol 3 speaks a command as `[0, id, name, parameters]'
;; and answers `[1, id, error, result]'; protocol 2 spoke objects whose
;; keys were `id', `name' and `parameters'.  The handshake says which
;; one the engine speaks, and the default is the one every current
;; Firefox speaks.
(define *gecko-protocol* (make-parameter 3))

(define (gecko-message id name parameters)
  "Return the Marionette message for ID, NAME and PARAMETERS.

The length is the byte length, because a title with an accent in it is
two bytes in a page and one character in a string, and Marionette
counts bytes."
  (let* ((message (if (>= (*gecko-protocol*) 3)
                    (vector 0 id name parameters)
                    (list (cons 'id id)
                          (cons 'name name)
                          (cons 'parameters parameters))))
         (json (json-write message))
         (length (bytevector-length (string->bytevector json "UTF-8"))))
    (format #f "~a:~a" length json)))

(define (gecko-payload line)
  "Return the JSON LINE carries, or #f when it carries none.

The host has already read the frame's length and its body, so the body
is the whole line: looking for the frame's closing `>` would stop at
the first `>` in an HTML page."
  (if (string? line) (json-read line) #f))

(define* (gecko-connect host port #:key (timeout 100))
  "Return the handle of the Marionette socket on PORT, or #f.

The socket is asked for repeatedly, because a browser that gave up on
the first refusal would be one that gave up before Firefox finished
starting."
  (let loop ((attempt 0))
    (cond ((>= attempt timeout) #f)
          ((catch #t
                  (lambda ()
                    (host-call host "tcp-connect"
                               (list (cons 'host "127.0.0.1")
                                     (cons 'port port))))
                  (lambda args #f))
           => (lambda (reply)
                (json-ref* reply 'handle #f)))
          (else (system "sleep 0.1") (loop (+ attempt 1))))))

(define (gecko-reply reply)
  "Return the ID, error and result of REPLY, a Marionette answer."
  (cond ((vector? reply)
         (values (json-ref* reply 1 -1)
                 (json-ref* reply 2 'null)
                 (json-ref* reply 3 #f)))
        ((json-object? reply)
         (values (json-ref* reply 'id -1)
                 (json-ref* reply 'error #f)
                 (json-ref* reply 'result #f)))
        (else (values -1 #f #f))))

(define (gecko-result result)
  "Return RESULT's `value', or RESULT when it carries no value."
  (if (and (json-object? result)
        (assq 'value result))
    (json-ref* result 'value #f)
    result))

(define* (gecko-call host socket name #:key (parameters '()) (timeout 400))
  "Send NAME with PARAMETERS on SOCKET, and return its result.

The handshake's line is read before the first question is asked,
because Marionette greets a client before it answers one.  A `null'
error is no error, because protocol 3 answers a successful command
with one."
  (let* ((id (next-identifier!))
         (message (gecko-message id name parameters)))
    (host-call host "tcp-send"
               (list (cons 'handle socket) (cons 'text message)))
    (let loop ((attempt 0))
      (if (>= attempt timeout)
        (error "navigisto: the engine did not answer" name)
        (let ((framed (host-call host "tcp-recv-frame"
                                 (list (cons 'handle socket)))))
          (if (json-object? framed)
            (let ((reply (gecko-payload (json-ref* framed 'text ""))))
              (call-with-values (lambda () (gecko-reply reply))
                (lambda (reply-id error result)
                  (if (equal? id reply-id)
                    (if (or (eq? error #f) (eq? error 'null))
                      (gecko-result result)
                      (error (format #f "navigisto: the engine refused ~a: ~a" name error)))
                    (loop (+ attempt 1))))))
            (loop (+ attempt 1))))))))

(define (gecko-handshake host socket)
  "Read the greeting Marionette sends, and return it."
  (let loop ((attempt 0))
    (if (>= attempt 50)
      #f
      (let ((framed (host-call host "tcp-recv-frame"
                               (list (cons 'handle socket)))))
        (if (json-object? framed)
          (gecko-payload (json-ref* framed 'text ""))
          (loop (+ attempt 1)))))))

(define (gecko-page host socket)
  "Return the page the Marionette session draws."
  (list (cons 'url (or (gecko-call host socket "WebDriver:GetCurrentURL") ""))
        (cons 'title (or (gecko-call host socket "WebDriver:GetTitle") ""))
        (cons 'html (or (gecko-call host socket "WebDriver:GetPageSource") ""))))

(define (gecko-dispatch host socket method params)
  "Return what METHOD with PARAMS answers on the Marionette session."
  (case method
    ((navigate)
     (gecko-call host socket "WebDriver:Navigate"
                 #:parameters (list (cons 'url (json-ref* params 'url #f))))
     (gecko-page host socket))
    ((reload)
     (gecko-call host socket "WebDriver:Refresh")
     (gecko-page host socket))
    ((back)
     (gecko-call host socket "WebDriver:Back")
     (gecko-page host socket))
    ((forward)
     (gecko-call host socket "WebDriver:Forward")
     (gecko-page host socket))
    ((title) (gecko-call host socket "WebDriver:GetTitle"))
    ((url) (gecko-call host socket "WebDriver:GetCurrentURL"))
    ((execute)
     (gecko-call host socket "WebDriver:ExecuteScript"
                 #:parameters (list (cons 'script (json-ref* params 'script ""))
                                    (cons 'args (vector)))))
    ((screenshot) (gecko-call host socket "WebDriver:TakeScreenshot"))
    (else (list (cons 'error (format #f "no ~a" method))))))

(define* (make-gecko-engine #:key (program "firefox") (port 2828)
                            (host-program "navigisto-host"))
  "Return the Gecko engine, drawn through Firefox's Marionette."
  (make-engine 'gecko
               '(navigate reload back forward title url execute screenshot)
               (lambda ()
                 (let* ((host (wire-open-pipe #:program host-program))
                        (spawned (host-call
                                  host "spawn"
                                  (list (cons 'program program)
                                        (cons 'args (list->vector
                                                     (list "--new-instance"
                                                           "-no-remote"
                                                           "-marionette"
                                                           "-headless"
                                                           "about:blank"))))))
                        (socket (gecko-connect host port))
                        (handshake (and socket (gecko-handshake host socket)))
                        (protocol (if (json-object? handshake)
                                    (json-ref* handshake
                                               'marionetteProtocol 3)
                                    3)))
                   ;; A socket without a greeting is not a session, and
                   ;; the page that says so is a page the browser draws.
                   (unless handshake
                     (error "navigisto: Marionette did not answer" port))
                   (parameterize ((*gecko-protocol* protocol))
                     (gecko-call host socket "WebDriver:NewSession"))
                   (let ((replies '()))
                     (make-wire
                      #:write-line
                      (lambda (line)
                        (let* ((request (json-read line))
                               (method (json-ref* request 'method "navigate"))
                               (params (json-ref* request 'params '()))
                               (value (parameterize
                                        ((*gecko-protocol* protocol))
                                        (gecko-dispatch
                                         host socket
                                         (if (string? method)
                                           (string->symbol method)
                                           method)
                                         params)))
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
                                                        (json-ref* spawned 'handle 0)))))
                               (lambda args #f))
                        (catch #t (lambda () (wire-close! host))
                               (lambda args #f))
                        #t)))))))
