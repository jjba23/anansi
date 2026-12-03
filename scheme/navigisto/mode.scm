;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A mode is what a buffer is for: the keymap a page is read with, the
;;; mode line it is drawn with, and the hook it runs when it is turned on.
;;; Major modes are the browser's own -- `navigisto-mode' for a page --
;;; and minors are everything else a buffer might want on top.
;;;
;;; The mode line is the status line under a window: the buffer's name,
;;; how far down the page the point is, the URL of the page, and the modes
;;; that are on.  It is drawn the same way whichever engine fetched the
;;; page, which is part of what makes the browser feel like one program
;;; rather than four.

;;; Code:

(define-module (navigisto mode)
  #:use-module (ice-9 format)
  #:use-module (navigisto buffer)
  #:use-module (navigisto hooks)
  #:use-module (navigisto keymap)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (<mode>
            make-mode
            mode?
            mode-name
            mode-keymap
            mode-line-format
            mode-hook
            define-major-mode!
            major-mode?
            major-mode-name
            derived-mode?
            enable-mode!
            disable-mode!
            mode-enabled?
            mode-line
            mode-line-string))

(define-record-type <mode>
  (make-mode name keymap line-format hook parent)
  mode?
  (name mode-name)
  (keymap mode-keymap)
  (line-format mode-line-format)
  (hook mode-hook)
  (parent mode-parent))

(define *major-modes* (make-hash-table))

(define* (define-major-mode! name #:key keymap (line-format '(mode-name "  "
                                                                        buffer-name))
                             (parent #f))
  "Define the major mode NAME, with its KEYMAP and its mode line.

A mode derived from another inherits the keymap it did not bring its own
of, because a page mode that copied the browser's keymap would be a
keymap that stopped following the browser's keys."
  (let* ((inherited (and parent (hash-ref *major-modes* parent #f)))
         (empty? (or (not keymap)
                   (zero? (hash-fold (lambda (key value count)
                                       (1+ count))
                                     0
                                     (keymap-bindings keymap)))))
         (keymap (if (and inherited empty?)
                   (mode-keymap inherited)
                   (or keymap (make-keymap))))
         (hook (string->symbol (format #f "~a-hook" name)))
         (mode (make-mode name keymap line-format hook parent)))
    (hash-set! *major-modes* name mode)
    mode))

(define (major-mode? name)
  "Return the major mode NAME as defined, or #f when it is not one."
  (hash-ref *major-modes* name #f))

(define (major-mode-name mode)
  "Return the name of MODE, or #f when it is not a mode."
  (and (mode? mode) (mode-name mode)))

(define (derived-mode? mode parent)
  "Return #t when MODE is derived from the mode PARENT, or is it."
  (let loop ((mode mode))
    (and (mode? mode)
      (if (eq? (mode-name mode) parent)
        #t
        (and (mode-parent mode) (loop (major-mode? (mode-parent mode))))))))

(define (enable-mode! buffer name)
  "Turn the major mode NAME on in BUFFER, and run its hook."
  (let ((mode (major-mode? name)))
    (unless mode (error "navigisto: no such major mode" name))
    (buffer-major-mode! buffer name)
    (run-hooks (mode-hook mode))
    buffer))

(define (disable-mode! buffer name)
  "Turn the minor mode NAME off in BUFFER, and return BUFFER."
  (let loop ((modes (buffer-minor-modes buffer)) (kept '()))
    (cond ((null? modes) (buffer-minor-modes! buffer (reverse kept)))
          ((equal? (car modes) name) (loop (cdr modes) kept))
          (else (loop (cdr modes) (cons (car modes) kept))))
    buffer))

(define (mode-enabled? buffer name)
  "Return #t when NAME is a major or a minor mode BUFFER has on."
  (or (eq? (buffer-major-mode buffer) name)
    (not (not (member name (buffer-minor-modes buffer))))))

;;; ---- The mode line ----------------------------------------------------------

(define (window-percentage buffer)
  "Return how far down the page the point of BUFFER is, as a percentage."
  (let ((length (buffer-length buffer)))
    (if (zero? length)
      100
      (inexact->exact
       (round (* 100 (/ (buffer-point buffer) length)))))))

(define (mode-line buffer)
  "Return the mode line of BUFFER, as a list of text and face pairs.

The URL is on the line so a person can see where they are without the
page saying so, and the percentage is left off when it is 100, since a
page that has been read to its end has nothing left to say."
  (let ((url (buffer-local buffer 'navigisto-url #f))
        (name (buffer-name buffer))
        (percentage (window-percentage buffer)))
    (append
     (list (list (format #f "~a" name) 'bold)
           (list "  " 'default))
     (if (= percentage 100)
       '()
       (list (list (format #f "~a%% " percentage) 'dim)))
     (if url
       (list (list (format #f "~a" url) 'link) (list "  " 'default))
       '())
     (list (list (format #f "~a" (buffer-major-mode buffer)) 'mode-line-inactive))
     (if (null? (buffer-minor-modes buffer))
       '()
       (list (list " " 'default)
             (list (string-join (map (lambda (mode)
                                       (if (symbol? mode)
                                         (symbol->string mode)
                                         (format #f "~a" mode)))
                                     (buffer-minor-modes buffer))
                                " ")
                   'mode-line-inactive))))))

(define (mode-line-string buffer)
  "Return the mode line of BUFFER as the one line a window draws."
  (apply string-append (map car (mode-line buffer))))

;;; The browser's own mode: the keys a page is read with.

(define *page-keymap* (make-keymap #:name 'navigisto-mode-keymap))
(define-key! *page-keymap* "B" 'navigisto-back)
(define-key! *page-keymap* "F" 'navigisto-forward)
(define-key! *page-keymap* "g" 'navigisto-reload)
(define-key! *page-keymap* "l" 'navigisto-back-history)
(define-key! *page-keymap* "r" 'navigisto-forward-history)
(define-key! *page-keymap* "w" 'navigisto-copy-url)
(define-key! *page-keymap* "<return>" 'navigisto-follow-link)
(define-key! *page-keymap* "TAB" 'navigisto-next-link)

(define-major-mode! 'navigisto-mode #:keymap *page-keymap*)
