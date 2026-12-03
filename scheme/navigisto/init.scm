;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; This is what a person's browser is before they have opened a page: the
;;; engines this computer has, the keys the browser answers to, and the
;;; engine a URL is opened with.
;;;
;;; An engine whose driver is not installed is left out rather than
;;; reported as an error, because a browser that refused to start when
;;; WebKit was missing would be a browser that could not draw a file on a
;;; computer with no engines at all.  What is installed is what is listed,
;;; and `M-x navigisto-switch-engine' lists exactly that.

;;; Code:

(define-module (navigisto init)
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (navigisto browse)
  #:use-module (navigisto engine)
  #:use-module (navigisto ibuffer)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (register-available-engines!
            init-browser!
            default-engine))

(define (lookup-constructor module constructor)
  "Return MODULE's CONSTRUCTOR, or #f when the module or the name is not there."
  (catch #t
         (lambda ()
           (let ((resolved (resolve-module module #:ensure #f)))
             (and resolved (module-ref resolved constructor))))
         (lambda args #f)))

(define (driver-installed? program)
  "Return #t when PROGRAM is on the path of this computer.

An engine whose driver is not installed is left out, because a browser
that listed Chrome on a computer with no Chrome would be a browser whose
`M-x navigisto-switch-engine' offered a page it could not draw."
  (or (string=? program "")
    (zero? (system (format #f "command -v ~a >/dev/null 2>&1" program)))))

(define (register-available-engines!)
  "Add every engine whose driver is installed, and return their names."
  (for-each
   (lambda (driver)
     (match driver
       ((module constructor program)
        (let ((found (lookup-constructor module constructor)))
          (when (and found (driver-installed? program))
            (catch #t
                   (lambda () (register-engine! (found)))
                   (lambda args #f)))))))
   '(((navigisto engines mock) make-mock-engine "")
     ((navigisto engines file) make-file-engine "")
     ((navigisto engines webkit) make-webkit-engine "WebKitWebDriver")
     ;; Ladybird's driver is the `WebDriver' program it ships, and its
     ;; browser is not what starts a driver on its own.
     ((navigisto engines ladybird) make-ladybird-engine "WebDriver")
     ((navigisto engines chrome) make-chrome-engine "google-chrome")
     ((navigisto engines gecko) make-gecko-engine "firefox")))
  (engine-names))

(define (local-url? url)
  "Return #t when URL names something on this computer.

A relative path that exists is a file too, because a person who typed
`README.org' in the directory they were in meant the file, and a browser
that started Chrome to draw it would be one that started a browser to
read a file."
  (and (string? url)
    (or (string-prefix? "/" url)
      (string-prefix? "./" url)
      (string-prefix? "../" url)
      (string-prefix? "~/" url)
      (string-prefix? "file:" url)
      (and (not (string-contains url "://"))
        (file-readable? url)))))

(define* (default-engine url)
  "Return the engine URL is opened with, or the first one there is.

A URL on this computer is drawn by the file engine, because a browser
that started Chrome to draw a README would be a browser that started a
browser to read a file."
  (let ((asked (getenv "NAVIGISTO_ENGINE")))
    (cond (asked (string->symbol asked))
          ((local-url? url) 'file)
          ((find-engine 'chrome) 'chrome)
          ((find-engine 'webkit) 'webkit)
          ((find-engine 'ladybird) 'ladybird)
          ((find-engine 'gecko) 'gecko)
          ((find-engine 'file) 'file)
          (else 'mock))))

(define* (init-browser! #:key (engine #f) (url #f))
  "Set the browser up with its engines and its keys, and return the engine.

The keys are bound after the engines are registered, because a key that
switched engines would have nothing to switch to if it were pressed
before the list of engines was read."
  (register-available-engines!)
  (bookmarks-load!)
  (init-keys!)
  (navigisto-start-over!)
  (let ((chosen (or engine (default-engine url))))
    (navigisto-engine! chosen)
    chosen))
