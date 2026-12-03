;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto prompt), the line the minibuffer asks for.
;;;
;;; The case that matters is that a prompt is a value and not a place: a
;;; keystroke is a function from the line to the line after it, which is what
;;; lets the drawing of a prompt and the reading of a key be two files.  So
;;; every test here types at a prompt the way a person does -- one function
;;; per keystroke -- and reads the answer back.

;;; Code:

(define-module (veritas unit prompt-spec)
  #:use-module (navigisto prompt)
  #:use-module (veritas veritas)
  #:export (spec))

(define prompt-test-suite
  (suite "prompt test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Line Is Typed Into And Deleted From"
      (let* ((line (make-prompt "Open URL: "))
             (typed (prompt-insert line "ht"))
             (more (prompt-insert typed "tp")))
        (assert-equal #:expect "http" #:got (prompt-text more)
          #:name "The characters typed are the line")
        (assert-equal #:expect 4 #:got (prompt-point more)
          #:name "And the point is after them")
        (assert-equal #:expect "htt"
          #:got (prompt-text (prompt-delete-backward more))
          #:name "DEL deletes the character before the point")
        (assert-equal #:expect "htt"
          #:got (prompt-text (prompt-delete-forward
                              (prompt-move more -1)))
          #:name "And the delete key the character after it")))

    (test "An Initial Line Is Asked With Its Point At Its End"
      (let ((line (make-prompt "Open URL: " #:initial "https://")))
        (assert-equal #:expect "https://" #:got (prompt-text line)
          #:name "The line starts as it was given")
        (assert-equal #:expect 8 #:got (prompt-point line)
          #:name "With the point after what it holds")
        (assert-equal #:expect "https://example.org"
          #:got (prompt-text (prompt-insert line "example.org"))
          #:name "So a person types where they were going to type")))

    (test "The Point Moves Within The Line And Not Past It"
      (let* ((line (prompt-insert (make-prompt "Search: ") "abc")))
        (assert-equal #:expect 0
          #:got (prompt-point (prompt-beginning line))
          #:name "The beginning is before the first character")
        (assert-equal #:expect 3
          #:got (prompt-point (prompt-end (prompt-beginning line)))
          #:name "And the end after the last")
        (assert-equal #:expect 0
          #:got (prompt-point (prompt-move line -9))
          #:name "Moving back past the beginning stops at the beginning")
        (assert-equal #:expect 3
          #:got (prompt-point (prompt-move line 9))
          #:name "And moving on past the end stops at the end")
        (assert-equal #:expect "abXc"
          #:got (prompt-text (prompt-insert (prompt-move line -1) "X"))
          #:name "A character is typed where the point is")))

    (test "Completion Is What The Choices Share"
      (let ((line (make-prompt "Engine: "
                               #:initial "webkit"
                               #:collection '("webkit" "gecko" "chrome"))))
        (assert-equal #:expect '("webkit")
          #:got (prompt-matches line)
          #:name "What was typed narrows the choices")
        (assert-equal #:expect "webkit"
          #:got (prompt-text (prompt-complete line))
          #:name "One choice is completed whole")
        (assert-equal #:expect "navigisto-scroll-"
          #:got (prompt-text
                 (prompt-complete
                  (make-prompt "M-x "
                               #:initial "navigisto-scroll"
                               #:collection '("navigisto-scroll-forward"
                                              "navigisto-scroll-backward"))))
          #:name "Several choices are completed to what they share")
        (assert-equal #:expect ""
          #:got (prompt-text
                 (prompt-complete
                  (make-prompt "M-x "
                               #:collection '("alpha" "beta"))))
          #:name "And choices that share nothing complete to nothing")))

    (test "Completion Ignores Case And Ends Where A Person Types"
      (let* ((line (make-prompt "Engine: "
                                #:initial "WEB"
                                #:collection '("WebKit" "Web")))
             (completed (prompt-complete line)))
        (assert-equal #:expect '("WebKit" "Web")
          #:got (prompt-matches line)
          #:name "A candidate matches what was typed in any case")
        (assert-equal #:expect "Web"
          #:got (prompt-text completed)
          #:name "And the completion is spelled as the candidate is")
        (assert-equal #:expect 3 #:got (prompt-point completed)
          #:name "With the point after it, ready to carry on typing")))

    (test "An Empty Line Answers What It Offered"
      (assert-equal #:expect "https://example.org"
        #:got (prompt-answer (make-prompt "Open URL: "
                                          #:default "https://example.org"))
        #:name "An empty line answers its default")
      (assert-equal #:expect "https://one"
        #:got (prompt-answer (make-prompt "Open URL: "
                                          #:initial "https://one"
                                          #:default "https://example.org"))
        #:name "And what was typed answers itself")
      (assert-equal #:expect ""
        #:got (prompt-answer (make-prompt "Search: "))
        #:name "A line with nothing to offer answers nothing"))))

(define (spec)
  (veritas-run prompt-test-suite))
