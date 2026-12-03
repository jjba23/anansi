;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The command line is deliberately small: a URL, an engine, and two
;;; things a script wants -- the text of a page, and the list of engines
;;; this computer has.  A browser that needed a configuration file to
;;; print a page would be a browser that could not print a page in a
;;; pipeline.
;;;
;;; `--render' prints the page as the browser reads it, which is the same
;;; text the terminal UI draws: that is what makes a page's reading
;;; testable without a terminal, and it is how the browser's own tests
;;; read pages without an engine.

;;; Code:

(define-module (navigisto main)
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (navigisto browse)
  #:use-module (navigisto buffer)
  #:use-module (navigisto engine)
  #:use-module (navigisto init)
  #:use-module (navigisto ui)
  #:use-module (navigisto util)
  #:use-module (navigisto version)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (main
            usage
            parse-arguments
            render-page
            run-browser))

(define (usage)
  "Return what the browser says about itself when it is asked how to run."
  (string-append
   "Usage: navigisto [options] [URL or file]\n"
   "\n"
   "An Emacs-like browser whose engine is a choice, not a fact.\n"
   "\n"
   "Options:\n"
   "  -e, --engine NAME   draw the page with engine NAME\n"
   "  -r, --render URL    print the page as the browser reads it\n"
   "  -l, --engines       list the engines this computer has\n"
   "  -V, --version        print the version and exit\n"
   "  -h, --help           print this and exit\n"
   "\n"
   "Keys in the page: B back, F forward, g reload, l back in history,\n"
   "r forward in history, w copy the URL, RET follow the link at the\n"
   "point, TAB the next link, C-x C-f open a URL, C-x C-r open a file,\n"
   "C-x b switch engine, M-x run a command by name, C-x C-c quit.\n"))

(define (parse-arguments arguments)
  "Return what ARGUMENTS asks for, as an alist of options and a URL.

The URL is what is left when the options are taken out, and an argument
that is neither an option nor a URL is a URL: a browser asked to open
`example.org' opens it, because a person who typed an address meant
the address."
  (let loop ((arguments arguments) (options '()) (url #f))
    (cond ((null? arguments) (list (cons 'options (reverse options))
                                   (cons 'url url)))
          ((member (car arguments) '("-h" "--help"))
           (loop (cdr arguments) (cons (cons 'help #t) options) url))
          ((member (car arguments) '("-V" "--version"))
           (loop (cdr arguments) (cons (cons 'version #t) options) url))
          ((member (car arguments) '("-l" "--engines"))
           (loop (cdr arguments) (cons (cons 'engines #t) options) url))
          ((member (car arguments) '("-e" "--engine"))
           (loop (cddr arguments)
                 (cons (cons 'engine (if (null? (cdr arguments))
                                       ""
                                       (cadr arguments)))
                       options)
                 url))
          ((member (car arguments) '("-r" "--render"))
           (loop (cddr arguments)
                 (cons (cons 'render (if (null? (cdr arguments))
                                       ""
                                       (cadr arguments)))
                       options)
                 url))
          ((string-prefix? "-" (car arguments))
           (loop (cdr arguments) (cons (cons 'unknown (car arguments)) options)
                 url))
          (else (loop (cdr arguments) options (car arguments))))))

(define (option options name default)
  "Return the value NAME holds in OPTIONS, or DEFAULT."
  (let ((pair (assq name options)))
    (if pair (cdr pair) default)))

(define (ensure-engine! engine)
  "Say which engine was asked for when it is not installed, and exit one.

An engine that is not installed is a browser that says so, rather than a
backtrace: a person who asked for an engine that is not here can install
it or ask for another one, and a person who is shown a backtrace cannot
tell which."
  (when (and engine (not (find-engine engine)))
    (format (current-error-port) "navigisto: no such engine ~a~%" engine)
    (display (usage) (current-error-port))
    (exit 1)))

(define* (render-page url #:key (engine #f) (width (navigisto-width)))
  "Print the text URL is read as, and return the page.

The page is read through the engine a person asked for, or the one the
URL is opened with, because a page printed by a different engine than
the one the browser draws would be a page a test could not trust.  The
text printed is the buffer's, which is the text the terminal UI draws: a
`--render' that printed the engine's HTML would print a page nobody
reads, and a pipeline that piped it would pipe a page's source."
  (init-browser! #:engine engine #:url url)
  (ensure-engine! engine)
  ;; A page printed by a pipeline is a browser that closes what it
  ;; started: an engine left running after `--render' returns is an
  ;; engine the next render finds already holding its session.
  (dynamic-wind
    (lambda () #f)
    (lambda ()
      (let ((page (browse-url url #:width width)))
        (let ((buffer (navigisto-buffer)))
          (when buffer
            (display (buffer-text buffer))
            (newline)))
        page))
    (lambda () (close-session!))))

(define* (run-browser #:key (url #f) (engine #f))
  "Open URL if it was given, and run the terminal UI, and return #t.

"
  (init-browser! #:engine engine #:url url)
  (ensure-engine! engine)
  (unless url
    (navigisto-message "C-x C-f opens a URL"))
  ;; A terminal that was interrupted, or that reached its end, is a browser
  ;; that closes its engine too: an engine left running after `ui-run'
  ;; would be a process the next browser finds on its port.
  (dynamic-wind
    (lambda () #f)
    (lambda ()
      (when url
        (browse-url url))
      (ui-run))
    (lambda () (close-session!))))

(define (main)
  "Run the browser the way the command line asked, and return #t."
  (let* ((parsed (parse-arguments (cdr (command-line))))
         (options (alist-ref parsed 'options '()))
         (url (alist-ref parsed 'url #f))
         (engine (let ((name (option options 'engine #f)))
                   (and name (not (string=? "" name)) (string->symbol name)))))
    (cond ((option options 'help #f)
           (display (usage))
           #t)
          ((option options 'version #f)
           (format #t "navigisto ~a~%" navigisto-version)
           #t)
          ((option options 'engines #f)
           (init-browser!)
           (for-each (lambda (name) (format #t "~a~%" name))
                     (engine-names))
           #t)
          ((option options 'unknown #f)
           (format (current-error-port) "navigisto: no option ~a~%"
                   (option options 'unknown ""))
           (display (usage) (current-error-port))
           (exit 2))
          ((option options 'render #f)
           (render-page (option options 'render "")
                        #:engine engine)
           #t)
          (url (run-browser #:url url #:engine engine))
          (else (run-browser #:engine engine)))))
