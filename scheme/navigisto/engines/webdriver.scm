;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; WebKit and Ladybird both answer W3C WebDriver, and W3C WebDriver is
;;; HTTP, which is a thing Guile already speaks.  So neither of them needs
;;; the Rust host, and a person who has WebKitGTK installed has a browser
;;; that draws real pages with nothing built besides this tree.
;;;
;;; The driver is turned into a wire rather than into a second kind of
;;; engine: `navigate' becomes a POST to the session's URL, `title' a GET
;;; of the session's title, and the page the driver answers with is the
;;; page every engine hands back.  That is why the browser above this file
;;; cannot tell a WebKit page from a mock one.
;;;
;;; The driver is started as a child and stopped with the session, because
;;; a driver left running after the browser quit would be a process the
;;; person would have to find and kill by hand.

;;; Code:

(define-module (navigisto engines webdriver)
  #:use-module (ice-9 format)
  #:use-module (ice-9 iconv)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 rdelim)
  #:use-module (navigisto engine)
  #:use-module (navigisto json)
  #:use-module (navigisto wire)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (web client)
  #:use-module (web response)
  #:use-module (web uri)
  #:export (make-webdriver-engine
            webdriver-request
            webdriver-wait
            webdriver-session
            webdriver-delete))

(define* (webdriver-request base path #:key (method 'GET) (body #f))
  "Return the JSON value the WebDriver server at BASE answers PATH with.

The answer is the `value' member of the reply, because W3C WebDriver
wraps everything it says in one, and a caller that read the wrapped
reply would be a caller that read a value three levels deep at every
call site."
  (let* ((uri (string-append base path))
         (bytes (and body (string->bytevector body "UTF-8")))
         (response (http-request uri
                                 #:method method
                                 #:body bytes
                                 #:headers (if body
                                             '((content-type
                                                . (application/json)))
                                             '())))
         (text (bytevector->string (read-response-body response) "UTF-8"))
         (reply (json-read text)))
    (if (json-object? reply)
      (json-ref* reply 'value #f)
      reply)))

(define (webdriver-wait base timeout)
  "Return #t when the driver at BASE answers within TIMEOUT tenths of a second."
  (let loop ((attempt 0))
    (cond ((>= attempt timeout) #f)
          ((catch #t
                  (lambda ()
                    (let ((status (webdriver-request base "/status")))
                      (and (json-object? status) #t)))
                  (lambda args #f))
           #t)
          (else (system "sleep 0.1") (loop (+ attempt 1))))))

(define (free-port)
  "Return a port this browser can ask a driver to listen on.

The port is taken from the browser's own process number rather than from
a table of ports, because two browsers started at once would otherwise
both ask for 4444 and the second would fail to start a driver."
  (let ((pid (catch #t getpid (lambda args 1000))))
    (+ 4400 (modulo pid 400))))

(define* (webdriver-session base #:key (capabilities '()))
  "Return the number of the session the driver at BASE opened, or #f."
  (let* ((body (json-write
                (list (cons 'capabilities
                            (list (cons 'alwaysMatch capabilities))))))
         (reply (catch #t
                       (lambda () (webdriver-request base "/session"
                                                     #:method 'POST #:body body))
                       (lambda args #f))))
    (and (json-object? reply)
      (let ((id (json-ref* reply 'sessionId #f)))
        (and (string? id) id)))))

(define (webdriver-delete base session)
  "Close the session SESSION on the driver at BASE, and return #t."
  (catch #t
         (lambda () (webdriver-request base (format #f "/session/~a" session)
                                       #:method 'DELETE))
         (lambda args #f))
  #t)

(define (string-of value)
  "Return VALUE when it is a string, and the empty string when it is not."
  (if (string? value) value ""))

(define* (webdriver-dispatch base session method params)
  "Return the page or the value METHOD answers for PARAMS on SESSION."
  (define (session-path path)
    (format #f "/session/~a~a" session path))
  (case method
    ((navigate)
     (let ((url (json-ref* params 'url #f)))
       (catch #t
              (lambda ()
                (webdriver-request base (session-path "/url") #:method 'POST
                                   #:body (json-write (list (cons 'url url)))))
              (lambda args #f))
       (list (cons 'url (string-of (webdriver-request base (session-path "/url"))))
             (cons 'title (string-of (webdriver-request base (session-path "/title"))))
             (cons 'html (string-of (webdriver-request base (session-path "/source")))))))
    ((reload)
     (catch #t (lambda () (webdriver-request base (session-path "/refresh")
                                             #:method 'POST #:body "{}"))
            (lambda args #f))
     (list (cons 'url (string-of (webdriver-request base (session-path "/url"))))
           (cons 'title (string-of (webdriver-request base (session-path "/title"))))
           (cons 'html (string-of (webdriver-request base (session-path "/source"))))))
    ((back forward)
     (catch #t (lambda () (webdriver-request base
                                             (session-path (if (eq? method 'back)
                                                             "/back"
                                                             "/forward"))
                                             #:method 'POST #:body "{}"))
            (lambda args #f))
     (list (cons 'url (string-of (webdriver-request base (session-path "/url"))))
           (cons 'title (string-of (webdriver-request base (session-path "/title"))))
           (cons 'html (string-of (webdriver-request base (session-path "/source"))))))
    ((title) (webdriver-request base (session-path "/title")))
    ((url) (webdriver-request base (session-path "/url")))
    ((execute)
     (let ((script (json-ref* params 'script "")))
       (let ((reply (webdriver-request
                     base (session-path "/execute/sync")
                     #:method 'POST
                     #:body (json-write (list (cons 'script script)
                                              (cons 'args (vector)))))))
         (list (cons 'value reply)))))
    ((screenshot) (webdriver-request base (session-path "/screenshot")))
    (else (list (cons 'error (format #f "no ~a" method))))))

(define* (make-webdriver-engine #:key (name 'webdriver)
                                (driver "WebKitWebDriver")
                                (arguments '("-p"))
                                (capabilities '())
                                (timeout 100))
  "Return the engine NAME drawn by the WebDriver DRIVER.

The driver is started with ARGUMENTS and the port appended, and the
session is closed with the wire, because a driver that outlived its
browser would be a window a person closed with a process still running
behind it."
  (make-engine name
               '(navigate reload back forward title url execute screenshot)
               (lambda ()
                 (let* ((port (free-port))
                        (base (format #f "http://127.0.0.1:~a" port))
                        (command (string-append
                                  driver " "
                                  (string-join (append arguments
                                                       (list (format #f "~a" port)))
                                               " ")))
                        (process (open-pipe* OPEN_BOTH "sh" "-c"
                                             (string-append command
                                                            " >/dev/null 2>&1")))
                        (session (and (webdriver-wait base timeout)
                                   (webdriver-session base #:capabilities
                                                      capabilities))))
                   (unless session (close-pipe process) (error "navigisto: the webdriver did not answer" driver))
                   (let ((replies '()))
                     (make-wire
                      #:write-line
                      (lambda (line)
                        (let* ((request (json-read line))
                               (method (json-ref* request 'method "navigate"))
                               (params (json-ref* request 'params '()))
                               (value (webdriver-dispatch
                                       base session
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
                        (webdriver-delete base session)
                        (catch #t (lambda () (close-pipe process))
                               (lambda args #f))
                        #t)))))))
