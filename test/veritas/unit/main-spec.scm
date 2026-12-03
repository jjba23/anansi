;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto main): the command line of the browser.
;;;
;;; What matters is that `--render' prints the page as the browser reads
;;; it, because a `--render' that printed the engine's HTML would print
;;; a page a pipeline would have to be a browser to read.

;;; Code:

(define-module (veritas unit main-spec)
  #:use-module (ice-9 textual-ports)
  #:use-module (navigisto init)
  #:use-module (navigisto main)
  #:use-module (navigisto util)
  #:use-module (veritas veritas)
  #:export (spec))

(define page-path "/tmp/navigisto-main-spec.html")

(define (contains? text needle)
  (not (not (string-contains text needle))))

(define (write-page! path)
  (call-with-output-file path
                         (lambda (port)
                           (display
                            (string-append
                             "<!doctype html><html><head><title>One</title></head>"
                             "<body><h1>One</h1><p>Words of One.</p></body></html>")
                            port))))

(define (option options name default)
  (let ((pair (assq name options)))
    (if pair (cdr pair) default)))

(define main-test-suite
  (suite "main test suite"
    #:shuffle? #f #:concurrent? #f
    (test "The Command Line Reads An Engine And A URL"
      (let ((parsed (parse-arguments '("-e" "mock" "https://one"))))
        (assert-equal #:expect "https://one"
          #:got (alist-ref parsed 'url #f)
          #:name "The URL is what is left")
        (assert-equal #:expect "mock"
          #:got (option (alist-ref parsed 'options '()) 'engine #f)
          #:name "And the engine it was asked for")))

    (test "An Unknown Option Is Read As Unknown"
      (let ((parsed (parse-arguments '("-z"))))
        (assert-equal #:expect "-z"
          #:got (option (alist-ref parsed 'options '()) 'unknown #f)
          #:name "An option that is not one is kept")))

    (test "A Page Is Printed As The Browser Reads It"
      (write-page! page-path)
      (init-browser!)
      (let ((printed (with-output-to-string
                      (lambda ()
                        (render-page page-path #:engine 'file)))))
        (assert-true (contains? printed "Words of One.")
          #:name "The output is the words of the page")
        (assert-equal #:expect #f
          #:got (string-contains printed "<")
          #:name "And it is not the HTML it was drawn from")))))

(define (spec)
  (veritas-run main-test-suite))
