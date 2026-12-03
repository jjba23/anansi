;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The minibuffer asks for one line -- a URL, a file name, a search, the name
;;; of a command -- and this module is that line: the text, where the point in
;;; it is, the choices it is being asked between, and the answer of an empty
;;; line.
;;;
;;; Everything here is a value: a prompt is not changed, it is asked to be the
;;; prompt after this character, or after this deletion.  That is what makes
;;; the line testable without a window -- a spec types into a prompt the way a
;;; person does, one function per keystroke -- and it is why the drawing of a
;;; prompt and the meaning of a keystroke in it are two separate files.
;;;
;;; Completion is the minibuffer's own, not a widget's: the candidates are a
;;; list, TAB is the beginning they all share, and two candidates that share
;;; nothing complete to what was typed.  A settings file that gives the
;;; browser a new command gives the minibuffer a new candidate for free.

;;; Code:

(define-module (navigisto prompt)
  #:use-module (ice-9 format)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (make-prompt
            prompt?
            prompt-prompt
            prompt-text
            prompt-point
            prompt-collection
            prompt-default
            prompt-require-match
            prompt-empty?
            prompt-insert
            prompt-delete-backward
            prompt-delete-forward
            prompt-move
            prompt-beginning
            prompt-end
            prompt-adopt
            prompt-matches
            prompt-common-prefix
            prompt-complete
            prompt-answer))

(define-record-type <prompt>
  (%make-prompt prompt text point collection default require-match)
  prompt?
  (prompt prompt-prompt)
  (text prompt-text)
  (point prompt-point)
  (collection prompt-collection)
  (default prompt-default)
  (require-match prompt-require-match))

(define* (make-prompt prompt #:key
                      (initial "")
                      (collection '())
                      (default #f)
                      (require-match #f))
  "Return a line being asked for with PROMPT, holding INITIAL, its point last.

A prompt starts with its point at the end of what it holds, because a person
who is being asked something already knows what they are about to change:
the URL of the page they are on, or the name of the command they meant."
  (%make-prompt prompt initial (string-length initial)
                collection default require-match))

(define (prompt-empty? line)
  "Return #t when nothing has been typed into LINE."
  (string-empty? (prompt-text line)))

(define (with line text point)
  "Return LINE holding TEXT with its point at POINT, clamped to TEXT."
  (%make-prompt (prompt-prompt line) text
                (max 0 (min point (string-length text)))
                (prompt-collection line)
                (prompt-default line)
                (prompt-require-match line)))

(define (prompt-insert line insert)
  "Return LINE with INSERT typed at its point, and the point after it."
  (let* ((text (prompt-text line))
         (point (prompt-point line))
         (joined (string-append (substring text 0 point)
                                insert
                                (substring text point (string-length text)))))
    (with line joined (+ point (string-length insert)))))

(define (prompt-delete-backward line)
  "Return LINE without the character before its point."
  (let* ((text (prompt-text line))
         (point (prompt-point line)))
    (if (zero? point)
      line
      (with line (string-append (substring text 0 (- point 1))
                                (substring text point (string-length text)))
            (- point 1)))))

(define (prompt-delete-forward line)
  "Return LINE without the character after its point."
  (let* ((text (prompt-text line))
         (point (prompt-point line)))
    (if (>= point (string-length text))
      line
      (with line (string-append (substring text 0 point)
                                (substring text (+ point 1) (string-length text)))
            point))))

(define (prompt-move line count)
  "Return LINE with its point COUNT characters along, and no further than its ends."
  (with line (prompt-text line) (+ (prompt-point line) count)))

(define (prompt-beginning line)
  "Return LINE with its point before everything it holds."
  (with line (prompt-text line) 0))

(define (prompt-end line)
  "Return LINE with its point after everything it holds."
  (with line (prompt-text line) (string-length (prompt-text line))))

(define (prompt-adopt line text)
  "Return LINE holding TEXT, with its point after it.

This is what a completion does: a line that completed to a longer word is a
line a person carries on typing at the end of."
  (with line text (string-length text)))

;;; ---- Completion -------------------------------------------------------------

(define (candidate-string candidate)
  "Return CANDIDATE as the string the minibuffer shows and completes to."
  (if (string? candidate) candidate (format #f "~a" candidate)))

(define (prompt-matches line)
  "Return the candidates LINE could be, in the order they were given.

A candidate matches when it begins with what has been typed, ignoring case,
because a person who typed `webkit' meant the engine called `WebKit' and a
minibuffer that made them spell it would be a minibuffer that knew better."
  (let ((needle (string-downcase (prompt-text line))))
    (filter (lambda (candidate)
              (string-prefix? needle (string-downcase candidate)))
            (map candidate-string (prompt-collection line)))))

(define (prompt-common-prefix one two)
  "Return the longest beginning ONE and TWO share."
  (let loop ((index 0))
    (if (or (>= index (string-length one))
          (>= index (string-length two))
          (not (char=? (string-ref one index) (string-ref two index))))
      (substring one 0 index)
      (loop (+ index 1)))))

(define (prompt-complete line)
  "Return LINE completed to what its candidates share, or LINE unchanged.

A single candidate is completed whole, because a collection of one is a
question with one answer; several candidates are completed to the beginning
they share, which is the part a person would have typed anyway."
  (let ((matches (prompt-matches line)))
    (cond ((null? matches) line)
          ((null? (cdr matches)) (prompt-adopt line (car matches)))
          (else
            (prompt-adopt line (fold prompt-common-prefix (car matches)
                                     (cdr matches)))))))

(define (prompt-answer line)
  "Return what LINE answers: what was typed, or DEFAULT when nothing was.

An empty answer is not an empty string: a person who pressed RET on a line
offering a URL said the URL."
  (let ((text (prompt-text line))
        (default (prompt-default line)))
    (cond ((string-empty? text) (or default ""))
          (else text))))
