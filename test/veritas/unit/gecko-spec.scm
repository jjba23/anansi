;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto engines gecko), the Marionette dialect the
;;; Gecko engine speaks.
;;;
;;; The cases that matter are the ones a page leans on.  Marionette counts
;;; a frame in bytes, so a title with an accent in it is two bytes in the
;;; frame and one character in a string; and the frame is a length and then
;;; its body, so a reader that looked for the frame's closing bracket would
;;; stop at the first `>' in an HTML page and draw a broken page rather
;;; than the page the engine answered.

;;; Code:

(define-module (veritas unit gecko-spec)
  #:use-module ((ice-9 iconv) #:select (string->bytevector))
  #:use-module (navigisto engines gecko)
  #:use-module (navigisto json)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-13)
  #:use-module (veritas veritas)
  #:export (spec))

(define (frame-length message)
  "Return the byte length MESSAGE says its body has."
  (let* ((colon (string-index message #\:))
         (length (string->number (substring message 0 colon))))
    length))

(define (frame-body message)
  "Return the body MESSAGE carries."
  (let ((colon (string-index message #\:)))
    (substring message (+ colon 1) (string-length message))))

(define gecko-test-suite
  (suite "gecko test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Message Is Framed In Bytes"
      (let* ((message (gecko-message 7 "WebDriver:GetTitle" '()))
             (body (frame-body message))
             (request (json-read body)))
        (assert-equal #:expect (bytevector-length (string->bytevector body "UTF-8"))
          #:got (frame-length message)
          #:name "The frame's length is the body's byte length")
        (assert-equal #:expect 0 #:got (json-ref* request 0 -1)
          #:name "A protocol 3 frame starts with its command kind")
        (assert-equal #:expect 7 #:got (json-ref* request 1 -1)
          #:name "And it carries the command's identifier")
        (assert-equal #:expect "WebDriver:GetTitle" #:got (json-ref* request 2 #f)
          #:name "And its command name")
        (assert-equal #:expect '() #:got (json-ref* request 3 #f)
          #:name "And its parameters")))

    (test "A Page With A Bracket In It Is Not Cut Short"
      (let* ((html "<html><body><p>one > two</p><a href=\"x\">x</a></body></html>")
             (framed (json-write (list (cons 'value html))))
             (page (gecko-payload framed)))
        (assert-equal #:expect #t
          #:got (not (not (assq 'value page)))
          #:name "The payload is a JSON object")
        (assert-equal #:expect html #:got (json-ref* page 'value #f)
          #:name "Its HTML is whole, including the arrow and the link")))

    (test "A Protocol 3 Answer Is Read As Its Value"
      (call-with-values
        (lambda ()
          (gecko-reply (json-read "[1,2,null,{\"value\":\"Two\"}]")))
        (lambda (id error result)
          (assert-equal #:expect 2 #:got id
            #:name "The answer's identifier is the request's")
          (assert-equal #:expect 'null #:got error
            #:name "A null error is no error")
          (assert-equal #:expect "Two" #:got (gecko-result result)
            #:name "And its value is the answer"))))

    (test "A Protocol 2 Answer Is Read As Its Value"
      (let ((reply (json-read
                    "{\"id\":3,\"error\":null,\"result\":{\"value\":\"Three\"}}")))
        (call-with-values (lambda () (gecko-reply reply))
          (lambda (id error result)
            (assert-equal #:expect 3 #:got id
              #:name "The answer's identifier is the request's")
            (assert-equal #:expect 'null #:got error
              #:name "A null error is no error")
            (assert-equal #:expect "Three" #:got (gecko-result result)
              #:name "And its value is the answer")))))))

(define (spec)
  (veritas-run gecko-test-suite))
