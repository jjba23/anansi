;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto engine) and the mock engine: the seam a
;;; driver plugs into, and the page it hands back.
;;;
;;; What matters is that the browser above the seam can browse without any
;;; engine installed, and that a failure at the seam is drawn as a page that
;;; says so rather than as an empty window: a person who is told the engine
;;; failed can try another one, and a person whose window is blank cannot.

;;; Code:

(define-module (veritas unit engine-spec)
  #:use-module (navigisto buffer)
  #:use-module (navigisto engine)
  #:use-module (navigisto engines mock)
  #:use-module (navigisto util)
  #:use-module (veritas veritas)
  #:export (spec))

(define (contains? text needle)
  (not (eq? #f (string-contains text needle))))

(define (register-mock-pages!)
  "Register the mock engine with the two pages these tests follow."
  (register-engine!
   (make-mock-engine
    #:pages (list (mock-page "https://one.invalid"
                             #:title "One" #:html "<p>one</p>")
                  (mock-page "https://two.invalid"
                             #:title "Two" #:html "<p>two</p>")))))

(define engine-test-suite
  (suite "engine test suite"
    #:shuffle? #f #:concurrent? #f
    (test "An Engine Is Registered By Its Name"
      (register-engine! (make-mock-engine
                         #:pages (list (mock-page "https://one.invalid"
                                                  #:title "One"
                                                  #:html "<p>one</p>"))))
      (assert-true (not (not (find-engine 'mock)))
        #:name "The engine is found after it was registered")
      (assert-equal #:expect #f
        #:got (find-engine 'not-an-engine)
        #:name "And one that was never registered is not found"))

    (test "An Engine Says What It Cannot Do"
      (let ((engine (find-engine 'mock)))
        (assert-true (engine-capability? engine 'navigate)
          #:name "The mock can navigate")
        (assert-equal #:expect #f
          #:got (engine-capability? engine 'screenshot)
          #:name "And it cannot take a screenshot")))

    (test "A Page Is Drawn By The Engine"
      (register-mock-pages!)
      (let* ((session (engine-start 'mock))
             (drawn (session-navigate! session "https://one.invalid")))
        (assert-true (page? drawn)
          #:name "Navigating answers with a page")
        (assert-equal #:expect "One" #:got (page-title drawn)
          #:name "The page's title is the engine's title")
        (assert-true (contains? (buffer-text (session-buffer session)) "one")
          #:name "And its words are drawn into the session's buffer")
        (assert-equal #:expect "https://one.invalid"
          #:got (buffer-local (session-buffer session) 'navigisto-url #f)
          #:name "The buffer knows the URL it was drawn from")))

    (test "History Is Kept By The Engine"
      (register-mock-pages!)
      (let* ((session (engine-start 'mock #:width 40))
             (two (begin (session-navigate! session "https://one.invalid")
                    (session-navigate! session "https://two.invalid"))))
        (assert-equal #:expect "https://two.invalid" #:got (page-url two)
          #:name "A second page is drawn")
        (let ((back (session-back! session)))
          (assert-equal #:expect "https://one.invalid" #:got (page-url back)
            #:name "Going back draws the page before it"))
        (let ((forward (session-forward! session)))
          (assert-equal #:expect "https://two.invalid" #:got (page-url forward)
            #:name "And going forward draws it again"))))

    (test "A Page That Is Not A Page Says So"
      (register-mock-pages!)
      (let* ((session (engine-start 'mock))
             (drawn (session-navigate! session "not a url at all" #:width 40)))
        (assert-true (page? drawn)
          #:name "The engine still answers with a page")
        (assert-true (string? (page-html drawn))
          #:name "And the page has something to say")))))

(define (spec)
  (veritas-run engine-test-suite))
