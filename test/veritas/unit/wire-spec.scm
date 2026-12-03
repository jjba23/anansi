;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto wire), the one line out and one line back
;;; every engine is spoken to with.
;;;
;;; The cases that matter are a reply that failed and a reply that came
;;; back for another request: a wire that reported a failure as a value
;;; would hide what the engine said, and a wire that matched a reply to the
;;; wrong request would draw one page and show another.

;;; Code:

(define-module (veritas unit wire-spec)
  #:use-module (navigisto json)
  #:use-module (navigisto wire)
  #:use-module (srfi srfi-13)
  #:use-module (veritas veritas)
  #:export (spec))

(define (answer request)
  (let ((id (json-ref* request 'id 0))
        (method (json-ref* request 'method "")))
    (if (string=? method "page")
      (list (cons 'id id) (cons 'ok #t)
            (cons 'value (list (cons 'title "One"))))
      (list (cons 'id id) (cons 'ok #f)
            (cons 'error "no such method")))))

(define wire-test-suite
  (suite "wire test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Request Is A Line Of JSON"
      (let* ((line (wire-request 7 "navigate" (list (cons 'url "https://one"))))
             (request (json-read line)))
        (assert-equal #:expect 7 #:got (json-ref* request 'id #f)
          #:name "The request carries its number")
        (assert-equal #:expect "navigate" #:got (json-ref* request 'method #f)
          #:name "And the method it asks for")))

    (test "A Reply Is Read As Whether And What"
      (assert-equal #:expect 'ok
        #:got (car (wire-reply "{\"ok\":true,\"value\":1}"))
        #:name "A reply that worked says so")
      (assert-equal #:expect '(error . "no")
        #:got (wire-reply "{\"ok\":false,\"error\":\"no\"}")
        #:name "A reply that failed says why"))

    (test "A Call Answers Whether It Worked And What It Gave"
      (let ((client (call-with-values (lambda () (wire-pair answer))
                      (lambda (client server) client))))
        (let ((ok? (car (call-with-values (lambda () (wire-call client "page" '()))
                          list))))
          (assert-true ok?
            #:name "A call that worked is #t")))
      (let ((client (call-with-values (lambda () (wire-pair answer))
                      (lambda (client server) client))))
        (assert-true (not (car (call-with-values
                                 (lambda () (wire-call client "missing" '()))
                                 list)))
          #:name "A call that failed is #f")))

    (test "A Closed Wire Still Says Something"
      (let* ((result (call-with-values
                       (lambda () (wire-call (make-wire) "page" '()))
                       list))
             (ok? (car result))
             (value (cadr result)))
        (assert-equal #:expect #f #:got ok?
          #:name "A closed wire does not work")
        (assert-true (string? value)
          #:name "And it still answers with a reason")))

    (test "A Number Is Matched To The Request That Asked For It"
      (let* ((pending '())
             (wire (make-wire
                    #:read-line (lambda ()
                                  (let ((line (car pending)))
                                    (set! pending (cdr pending))
                                    line))
                    #:write-line
                    (lambda (line)
                      (let* ((request (json-read line))
                             (id (json-ref* request 'id 0)))
                        (set! pending
                              (list (json-write (list (cons 'id (+ id 1))
                                                      (cons 'ok #t)
                                                      (cons 'value "wrong")))
                                    (json-write (list (cons 'id id)
                                                      (cons 'ok #t)
                                                      (cons 'value "right")))))
                        line))))
             (result (call-with-values
                       (lambda () (wire-call wire "page" '()))
                       list)))
        (assert-equal #:expect "right" #:got (cadr result)
          #:name "The reply numbered for this request is the one taken")))))

(define (spec)
  (veritas-run wire-test-suite))
