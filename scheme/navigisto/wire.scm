;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The browser talks to a wire, and a wire carries one JSON line out and
;;; one JSON line back.  It is deliberately the smallest thing an engine
;;; needs: a request with a number, a method and its arguments, and a reply
;;; with the same number, whether it worked, and either a value or the
;;; reason it did not.
;;;
;;; The numbering is what makes a wire usable by a browser rather than by a
;;; script: two requests can be in flight, and the reply that comes back is
;;; matched to the request that asked for it rather than to the one that
;;; was sent first.  Nothing here names an engine, which is why a driver is
;;; a translation and not a transport.

;;; Code:

(define-module (navigisto wire)
  #:use-module ((ice-9 rdelim) #:select (read-line))
  #:use-module (ice-9 popen)
  ;; `read-line' is what the pipe wire reads the host's lines with, and it
  ;; is in `(ice-9 rdelim)' rather than in `(ice-9 textual-ports)'.
  #:use-module (ice-9 textual-ports)
  #:use-module (navigisto json)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (<wire>
            make-wire
            wire?
            wire-call
            wire-notify
            wire-close!
            wire-open-pipe
            wire-pair
            wire-alive?
            wire-request
            wire-reply
            wire-read-line
            wire-write-line
            next-identifier!))

(define-record-type <wire>
  (%make-wire read-line write-line close alive?)
  wire?
  (read-line wire-read-line)
  (write-line wire-write-line)
  (close wire-close)
  (alive? wire-alive?))

(define* (make-wire #:key read-line write-line (close #f))
  "Return a wire that carries one line out and one line back at a time.

A wire with no read line is a wire that has been closed: a driver can
still hold it and ask it questions, and each question fails with a
reason rather than with whatever an unbound variable would say."
  (%make-wire (or read-line (lambda () ""))
              (or write-line (lambda (line) line))
              (or close (lambda () #t))
              (lambda () #t)))

(define *identifier* (make-parameter 0))

(define (next-identifier!)
  "Return the next request number, which is what a reply is matched to."
  (*identifier* (+ 1 (*identifier*)))
  (*identifier*))

(define (wire-request number method params)
  "Return the JSON line a request for NUMBER, METHOD and PARAMS is sent as."
  (json-write (list (cons 'id number)
                    (cons 'method method)
                    (cons 'params params))))

(define (wire-reply line)
  "Return the reply LINE holds, as `(ok . value)' or `(error . message)'."
  (if (= 0 (string-length (string-trim-both (if (string? line) line ""))))
    (cons 'error "the wire is closed")
    (let ((reply (json-read line)))
      (cond ((not (json-object? reply))
             (cons 'error "the reply is not an object"))
            ((eq? (json-ref* reply 'ok #f) #t)
             (cons 'ok (json-ref* reply 'value #f)))
            (else
              (cons 'error (or (json-ref* reply 'error #f)
                             "the reply gave no reason")))))))

(define* (wire-call wire method params #:key (timeout 400))
  "Send METHOD with PARAMS on WIRE, and answer whether it worked and its value.

It answers two values: `#t' and the value, or `#f' and the reason.  A
driver that turned a failure into a value would be a driver that hid what
the engine said.  A reply numbered for another request is read past
rather than taken for this one's, because two requests can be in flight
and the reply that arrived first is not always the one that was asked
first."
  (let ((number (next-identifier!)))
    ((wire-write-line wire) (wire-request number method params))
    (let loop ((attempt 0))
      (let* ((line ((wire-read-line wire)))
             (reply (wire-reply line)))
        (cond ((eq? (car reply) 'error) (values #f (cdr reply)))
              ((>= attempt timeout)
               (values #f "the wire never answered this request"))
              ((equal? number (json-ref* (json-read line) 'id #f))
               (values #t (cdr reply)))
              (else (loop (+ attempt 1))))))))

(define (wire-notify wire method params)
  "Send METHOD with PARAMS on WIRE without waiting for its reply."
  ((wire-write-line wire) (wire-request (next-identifier!) method params))
  wire)

(define (wire-close! wire)
  "Close WIRE, and return #f."
  ((wire-close wire))
  #f)

;;; ---- The wires the browser can make -----------------------------------------

(define* (wire-open-pipe #:key (program "navigisto-host") (arguments '()))
  "Return a wire that talks to PROGRAM, the Rust host by default.

The host is a child of the browser rather than a service, because a
browser that needed a daemon started for it would not be a browser a
person can run from a terminal."
  (let* ((command (string-join (cons program arguments) " "))
         (port (open-pipe* OPEN_BOTH "sh" "-c" command)))
    (make-wire #:read-line (lambda ()
                             (let ((line (read-line port)))
                               (if (eof-object? line) "" line)))
               #:write-line (lambda (line)
                              (display line port)
                              (newline port)
                              (force-output port)
                              line)
               #:close (lambda ()
                         (catch #t (lambda () (close-pipe port)) (lambda args #f))
                         #t))))

(define (wire-pair handler)
  "Return two wires that talk to each other, with HANDLER answering.

The client wire is the one a driver holds, and the server wire is the one
a test holds: the handler answers what a real engine would answer, which
is what makes a driver testable without an engine installed."
  (let* ((to-server '())
         (to-client '())
         (deliver (lambda (line)
                    (let ((answer (handler (json-read line))))
                      (set! to-client
                            (append to-client (list (json-write answer)))))))
         (client (make-wire
                  #:read-line (lambda ()
                                (if (null? to-client)
                                  "{\"ok\":false,\"error\":\"closed\"}"
                                  (let ((line (car to-client)))
                                    (set! to-client (cdr to-client))
                                    line)))
                  #:write-line (lambda (line)
                                 (set! to-server (append to-server (list line)))
                                 (deliver line)
                                 line)
                  #:close (lambda () #t)))
         (server (make-wire
                  #:read-line (lambda ()
                                (if (null? to-server)
                                  "{\"ok\":false,\"error\":\"closed\"}"
                                  (let ((line (car to-server)))
                                    (set! to-server (cdr to-server))
                                    line)))
                  #:write-line (lambda (line) (deliver line) line)
                  #:close (lambda () #t))))
    (values client server)))
