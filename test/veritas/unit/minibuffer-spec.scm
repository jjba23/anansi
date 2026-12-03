;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto minibuffer), the one line at the bottom of a
;;; frame that asks for something.
;;;
;;; Reading is separated from asking, so the cases here run with no terminal
;;; attached: the reader the user interface installs is a parameter, and a
;;; run that installs none reads the input port.  That is what lets a
;;; command's prompt be tested, and it is also what lets a page be opened
;;; from a script.

;;; Code:

(define-module (veritas unit minibuffer-spec)
  #:use-module (ice-9 optargs)
  #:use-module (navigisto minibuffer)
  #:use-module (navigisto util)
  ;; A reader is called with the keywords its caller needs, so the stand-in
  ;; here accepts whatever it is given, as the interface's own reader does.
  #:use-module (veritas veritas)
  #:export (spec))

(define (answer-with text thunk)
  "Call THUNK with TEXT as its input, and return what it answered.

The prompt is drawn into a string that is thrown away on purpose: it is
drawn for a person and there is none here, so what it drew is not part of
what is asserted, and the answer is what is left."
  (with-input-from-string text
                          (lambda ()
                            (parameterize ((current-output-port (open-output-string)))
                              (thunk)))))

(define (prompt-of text thunk)
  "Call THUNK with TEXT as its input, and return what it wrote."
  (with-output-to-string
   (lambda () (with-input-from-string text thunk))))

(define (try-number text)
  "Read a number from TEXT, its complaint discarded, and return the answer."
  (parameterize ((current-error-port (open-output-string)))
    (answer-with text (lambda () (read-number "Zoom: ")))))

(define minibuffer-test-suite
  (suite "minibuffer test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Prompt Is Answered From The Input Port"
      (assert-equal #:expect "typed answer"
        #:got (answer-with "typed answer\n"
                           (lambda () (read-from-minibuffer "URL: ")))
        #:name "The line that was read is the answer")
      (assert-equal #:expect "URL: "
        #:got (prompt-of "answer\n"
                         (lambda () (read-from-minibuffer "URL: ")))
        #:name "And the prompt is written before it"))

    (test "An Empty Answer Is The Default"
      (assert-equal #:expect "https://example.invalid"
        #:got (answer-with "\n"
                           (lambda ()
                             (read-from-minibuffer
                              "URL: "
                              #:default "https://example.invalid")))
        #:name "A line with nothing on it answers the default"))

    (test "End Of File Is A Person Who Quit"
      (assert-true (not (answer-with ""
                                     (lambda () (read-from-minibuffer "URL: "))))
        #:name "No answer at all is #f, not an empty page"))

    (test "The History Is Kept Newest First, Once Each"
      (minibuffer-history-forget! 'navigisto-url-history)
      (minibuffer-history-add! 'navigisto-url-history "https://one.invalid")
      (minibuffer-history-add! 'navigisto-url-history "https://two.invalid")
      (minibuffer-history-add! 'navigisto-url-history "https://two.invalid")
      (assert-equal #:expect '("https://two.invalid" "https://one.invalid")
        #:got (minibuffer-history 'navigisto-url-history)
        #:name "The same entry twice in a row is kept once")
      (minibuffer-history-forget! 'navigisto-url-history)
      (assert-equal #:expect '()
        #:got (minibuffer-history 'navigisto-url-history)
        #:name "And the history can be forgotten"))

    (test "A Typed Number Is A Number"
      (assert-equal #:expect 150 #:got (try-number "150\n")
        #:name "A typed number is read as one")
      (assert-true (not (try-number "bigger\n"))
        #:name "Something that is not a number is reported and answered #f"))

    (test "A Choice Is One Of Its Collection"
      (assert-equal #:expect "chrome"
        #:got (answer-with "chrome\n"
                           (lambda ()
                             (completing-read "Engine: "
                                              '("chrome" "gecko" "webkit"))))
        #:name "A choice in the collection is taken")
      (assert-true
        (not (answer-with "netscape\n"
                          (lambda ()
                            (completing-read "Engine: "
                                             '("chrome" "gecko")))))
        #:name "A choice that is not one of them is not taken")
      (assert-equal #:expect "netscape"
        #:got (answer-with "netscape\n"
                           (lambda ()
                             (completing-read "Command: "
                                              '("chrome" "gecko")
                                              #:require-match #f)))
        #:name "And a typed choice is taken when it does not have to match"))

    (test "A Reader Installed By The Interface Answers Instead"
      (parameterize ((*minibuffer-reader*
                      (lambda* (prompt #:key
                                       initial-input history default
                                       collection require-match
                                       #:allow-other-keys)
                        "read by the interface")))
        (assert-equal #:expect "read by the interface"
          #:got (read-from-minibuffer "URL: ")
          #:name "The installed reader is what asks")))))

(define (spec)
  (veritas-run minibuffer-test-suite))
