;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A mock engine is an engine that has no browser behind it: it answers
;;; the protocol with pages written in Scheme, which is what makes the
;;; browser's own tests possible without Chrome, Firefox or Ladybird
;;; installed, and what makes a driver testable without a display.
;;;
;;; It keeps history the way a browser does -- a list and a position --
;;; because back and forward are the browser's ideas and not an engine's,
;;; and a mock that had no history would be a mock no browsing test could
;;; use.

;;; Code:

(define-module (navigisto engines mock)
  #:use-module (ice-9 format)
  #:use-module (navigisto engine)
  #:use-module (navigisto json)
  #:use-module (navigisto util)
  #:use-module (navigisto wire)
  #:use-module (srfi srfi-1)
  #:export (make-mock-engine
            mock-page
            mock-title))

(define* (mock-page url #:key (title "Untitled") (html #f))
  "Return the page URL is drawn as in the mock engine."
  (list (cons 'url url)
        (cons 'title title)
        (cons 'html (or html
                      (format #f "<h1>~a</h1><p>A mock page for ~a.</p>"
                              title url)))))

(define *pages* (make-parameter '()))

(define* (mock-title url #:key (pages (*pages*)))
  "Return the title the mock engine gives URL."
  (let ((page (find (lambda (page) (string=? url (cdr (assq 'url page))))
                    pages)))
    (and page (cdr (assq 'title page)))))

(define (mock-html-for url pages)
  "Return the reply body the mock engine draws URL with."
  (let ((page (find (lambda (page) (string=? url (cdr (assq 'url page))))
                    pages)))
    (if page
      page
      (mock-page url #:title "Mock page"
                 #:html (format #f "<h1>~a</h1><p>Mock page.</p>" url)))))

(define* (make-mock-engine #:key (pages '()))
  "Return the mock engine, drawing the PAGES it was given.

A page it was not given is still a page, because a mock that answered
nothing to a URL it had not heard of would make every browsing test have
to list every URL it follows."
  (let ((history '()) (position -1))
    (define (current)
      (and (< -1 position (length history)) (list-ref history position)))
    (define (answer request)
      (let* ((id (json-ref* request 'id 0))
             (method (json-ref* request 'method ""))
             (params (json-ref* request 'params '()))
             (url (json-ref* params 'url #f)))
        (list
         (cons 'id id)
         (cons 'ok #t)
         (cons 'value
               (case (string->symbol method)
                 ((navigate)
                  (set! history (append history (list (mock-html-for url pages))))
                  (set! position (1- (length history)))
                  (current))
                 ((reload) (or (current)
                             (let ((page (mock-html-for url pages)))
                               (set! history (append history (list page)))
                               (set! position (1- (length history)))
                               page)))
                 ((back)
                  (if (> position 0)
                    (begin (set! position (1- position)) (current))
                    (current)))
                 ((forward)
                  (if (< position (1- (length history)))
                    (begin (set! position (1+ position)) (current))
                    (current)))
                 ((title) (or (mock-title url #:pages pages) "Mock page"))
                 ((execute)
                  (list (cons 'value "mock")
                        (cons 'url (and (current) (cdr (assq 'url (current)))))))
                 (else
                   (list (cons 'ok #f)
                         (cons 'error
                               (format #f "the mock engine has no ~a" method)))))))))
    (make-engine 'mock
                 '(navigate reload back forward title execute)
                 (lambda ()
                   (call-with-values (lambda () (wire-pair answer))
                     (lambda (client server) client))))))
