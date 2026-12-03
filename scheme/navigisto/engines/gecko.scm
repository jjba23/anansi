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
  #:use-module (navigisto json)
  #:use-module (navigisto wire)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (make-gecko-engine
            gecko-message
            gecko-payload
            gecko-call
            gecko-connect
            gecko-page))

(define *identifier* (make-parameter 0))

(define (next-identifier!)
  (*identifier* (+ 1 (*identifier*)))
  (*identifier*))

(define* (host-call host method params)
  "Send METHOD to the Rust host HOST and return its value, or raise its reason."
  (call-with-values (lambda () (wire-call host method params))
    (lambda (ok? value)
      (if ok? value (error "navigisto: the host failed" value)))))

(define (gecko-message id name parameters)
  "Return the Marionette message for ID, NAME and PARAMETERS.

The length is the byte length, because a title with an accent in it is
two bytes in a page and one character in a string, and Marionette
counts bytes."
  (let* ((json (json-write (list (cons 'id id)
                                 (cons 'name name)
                                 (cons 'parameters parameters))))
         (length (bytevector-length (string->bytevector json "UTF-8"))))
    (format #f "<~a:~a>" length json)))

(define (gecko-payload line)
  "Return the JSON LINE carries, or #f when it carries none."
  (if (string? line)
    (let ((start (string-index line #\<))
          (colon (string-index line #\:)))
      (if (and start colon (< start colon))
        (let* ((body (substring line (+ colon 1) (string-length line)))
               (end (string-index body #\>)))
          ;; The frame ends with `>', and the whitespace a protocol
          ;; writes before its message is trimmed with the default
          ;; set: srfi-13's set argument is a char set, and a string
          ;; given there is a type error.
          (json-read (string-trim-right
                      (if end (substring body 0 end) body))))
        #f))
    #f))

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

(define* (gecko-call host socket name #:key (parameters '()) (timeout 400))
  "Send NAME with PARAMETERS on SOCKET, and return its result.

The handshake's line is read before the first question is asked,
because Marionette greets a client before it answers one."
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
              (if (and (json-object? reply)
                    (equal? id (json-ref* reply 'id -1)))
                (let ((error (json-ref* reply 'error #f)))
                  (if error
                    (error "navigisto: the engine refused" name error)
                    (json-ref* reply 'result #f)))
                (loop (+ attempt 1))))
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
                                                     (list "-marionette"
                                                           "-headless"
                                                           "about:blank"))))))
                        (socket (gecko-connect host port))
                        (handshake (and socket (gecko-handshake host socket))))
                   ;; A socket without a greeting is not a session, and
                   ;; the page that says so is a page the browser draws.
                   (unless handshake
                     (error "navigisto: Marionette did not answer" port))
                   (gecko-call host socket "WebDriver:NewSession"
                               #:parameters (list (cons 'capabilities
                                                        (list))))
                   (let ((replies '()))
                     (make-wire
                      #:write-line
                      (lambda (line)
                        (let* ((request (json-read line))
                               (method (json-ref* request 'method "navigate"))
                               (params (json-ref* request 'params '()))
                               (value (gecko-dispatch
                                       host socket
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
                                                        (json-ref* spawned 'handle 0)))))
                               (lambda args #f))
                        (catch #t (lambda () (wire-close! host))
                               (lambda args #f))
                        #t)))))))
