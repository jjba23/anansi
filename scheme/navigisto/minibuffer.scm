;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The minibuffer is the one line at the bottom of the frame that asks for
;;; something: a URL, a file name, a command (`M-x'), a buffer to switch to.
;;; It is where a command's interactive specification reads its arguments.
;;;
;;; Reading is separated from asking on purpose.  `read-from-minibuffer' asks
;;; the reader installed by the user interface, and a reader that is not
;;; installed -- a run under `--batch', or a command run by the suite --
;;; reads a line from the input port instead.  So a command's specification
;;; is one procedure that runs in both, and a page can be opened in a script
;;; with no terminal attached.
;;;
;;; History is keyed by what is being asked for, not by which command asked:
;;; every URL shares one history, which is what makes `C-x C-f' offer the
;;; page that was opened last, and what a person expects of a browser's
;;; address line.

;;; Code:

(define-module (navigisto minibuffer)
  #:use-module (ice-9 format)
  ;; `read-line' is (ice-9 rdelim)'s, and it is what reads the answer a
  ;; run with no terminal attached is given.
  #:use-module (ice-9 rdelim)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (*minibuffer-reader*
            *minibuffer-completer*
            read-from-minibuffer
            completing-read
            read-with-change
            read-string
            read-number
            read-url
            read-file-name
            minibuffer-history
            minibuffer-history-add!
            minibuffer-history-forget!))

;;; The reader the user interface installs: called with the prompt and the
;;; keyword arguments, and answering with the string that was typed.  A
;;; reader that answers #f is a person who quit, and the command that asked
;;; is not run.
(define *minibuffer-reader* (make-parameter #f))

;;; The completer the user interface installs, which is what turns a
;;; collection into the list a person chooses between; without one every
;;; candidate is offered as it is, which is enough for a suite.
(define *minibuffer-completer* (make-parameter #f))

(define *history* (make-hash-table))

(define* (minibuffer-history key #:optional (default '()))
  "Return the history kept under KEY, newest first."
  (hash-ref *history* key default))

(define (minibuffer-history-add! key entry)
  "Add ENTRY to the history KEY, and return the history.

The same entry twice in a row is kept once: a person who opens one page
repeatedly wants the page before it offered, not the same page ten times."
  (let* ((previous (minibuffer-history key))
         (history (if (and (pair? previous) (string=? (car previous) entry))
                    previous
                    (cons entry previous))))
    (hash-set! *history* key history)
    history))

(define* (minibuffer-history-forget! #:optional (key #f))
  "Forget the history KEY, or every history when KEY is #f."
  (if key
    (hash-remove! *history* key)
    (hash-clear! *history*)))

(define (read-line-from-port prompt)
  "Ask PROMPT on the output port, and return the line read from the input one.

End of file is a person who quit, and answers #f rather than an empty
string: an empty string is a page with no address, which is not a page."
  (display prompt (current-output-port))
  (force-output (current-output-port))
  (let ((line (read-line (current-input-port))))
    (if (eof-object? line) #f line)))

(define* (read-from-minibuffer prompt
                               #:key
                               (initial-input "")
                               (history 'minibuffer-history)
                               (default #f))
  "Ask PROMPT in the minibuffer, and return what was typed.

A person who quits -- `C-g', or end of file from a script -- answers #f,
and a command that asked does not run.  An answer that is empty is
DEFAULT, which is what a prompt offering the current URL answers when
`RET' is pressed on an empty line."
  (let* ((reader (*minibuffer-reader*))
         (answer (if reader
                   (reader prompt
                           #:initial-input initial-input
                           #:history history
                           #:default default)
                   (read-line-from-port prompt))))
    (cond ((not answer) #f)
          ((string-empty? answer) (or default ""))
          (else
            (minibuffer-history-add! history answer)
            answer))))

(define* (read-with-change prompt on-change #:key (initial-input "") (default #f))
  "Ask PROMPT and call ON-CHANGE with the line after every edit it is given.

This is what a search is: the answer is not what was typed but what typing
did, and the reader that can call back is the reader a search needs.  A
browser with no window cannot call back, and answers a line from its input
port as it does for every other prompt."
  (let ((reader (*minibuffer-reader*)))
    (if reader
      (reader prompt
              #:initial-input initial-input
              #:default default
              #:on-change on-change)
      (read-line-from-port prompt))))

(define* (read-string prompt #:key (initial-input "") (history 'minibuffer-history))
  "Ask PROMPT and return the string typed, or #f when the person quit."
  (read-from-minibuffer prompt
                        #:initial-input initial-input
                        #:history history))

(define* (read-number prompt #:key (initial-input ""))
  "Ask PROMPT and return the number typed, or #f when it is not a number.

A number that was not typed is reported in the echo area and answers #f,
so a zoom level of `bigger' is a message and not a browser that broke."
  (let ((answer (read-from-minibuffer prompt #:initial-input initial-input)))
    (and answer
      (let ((number (string->number (string-trim-both answer))))
        (or number
          (begin
            (format (current-error-port) "navigisto: not a number: ~a~%"
                    answer)
            #f))))))

(define* (read-url prompt #:key (default #f))
  "Ask PROMPT for a URL, offering DEFAULT as the answer of an empty line."
  (read-from-minibuffer prompt
                        #:initial-input (or default "")
                        #:history 'navigisto-url-history
                        #:default default))

(define* (read-file-name prompt #:key (default #f))
  "Ask PROMPT for a file name, offering DEFAULT as the empty answer."
  (read-from-minibuffer prompt
                        #:initial-input (or default "")
                        #:history 'navigisto-file-history
                        #:default default))

(define* (completing-read prompt collection
                          #:key
                          (require-match #t)
                          (history 'minibuffer-history)
                          (initial-input ""))
  "Ask PROMPT and return one of COLLECTION, or what was typed.

Without REQUIRE-MATCH a typed answer that is not in COLLECTION is
accepted, which is what `M-x' needs to run a command that was defined
after the collection was read; with it a typed answer that is not one of
the collection is reported and asked again, which is what choosing an
engine or a buffer needs."
  (let* ((completer (*minibuffer-completer*))
         (candidates (if completer
                       (completer collection prompt)
                       collection))
         (reader (*minibuffer-reader*))
         (answer (if reader
                   (reader prompt
                           #:collection candidates
                           #:require-match require-match
                           #:initial-input initial-input
                           #:history history)
                   (begin
                     (display (format #f "~a~%" (string-join candidates "  "))
                              (current-output-port))
                     (read-line-from-port prompt)))))
    (cond ((not answer) #f)
          ((member answer candidates) answer)
          (require-match (format (current-error-port)
                                 "navigisto: not one of the choices: ~a~%"
                                 answer)
            #f)
          (else answer))))
