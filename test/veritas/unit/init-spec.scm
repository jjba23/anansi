;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto init): the engines this computer has, and the
;;; engine a URL is opened with.
;;;
;;; What matters is that a local page is drawn by the file engine and not
;;; by Chrome, because a browser that started Chrome to read a README would
;;; be a browser that started a browser to read a file.

;;; Code:

(define-module (veritas unit init-spec)
  #:use-module (navigisto engine)
  #:use-module (navigisto init)
  #:use-module (navigisto util)
  #:use-module (veritas veritas)
  #:export (spec))

(define init-test-suite
  (suite "init test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Local Page Is Opened With The File Engine"
      (assert-equal #:expect 'file #:got (default-engine "/tmp/one.html")
        #:name "A path is a file")
      (assert-equal #:expect 'file
        #:got (default-engine "file:///tmp/one.html")
        #:name "And a file:// URL is a file too")
      (assert-equal #:expect 'file #:got (default-engine "~/notes.org")
        #:name "And a home directory's file is a file"))

    (test "The Mock Engine Is Always Registered"
      (init-browser!)
      (assert-true (not (not (find-engine 'mock)))
        #:name "The mock engine is registered")
      (assert-true (not (not (find-engine 'file)))
        #:name "The file engine is registered")
      (assert-true (not (not (engine-names)))
        #:name "And the browser names the engines it has"))))

(define (spec)
  (veritas-run init-test-suite))
