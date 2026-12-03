;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; An engine is a name, a way to open a session with it, and what it can
;;; do.  Everything above this file -- buffers, windows, commands, keys --
;;; knows only those things, and that is what makes the browser backend
;;; agnostic: a browser that asked an engine for its own DOM would be a
;;; browser that stopped working when the engine changed.
;;;
;;; What an engine hands back is a page: the page's HTML, its title and its
;;; URL.  Nothing above this file has seen an engine's protocol, and nothing
;;; below it has seen a buffer.  That is the seam, and it is the only seam
;;; in the program.

;;; Code:

(define-module (navigisto engine)
  #:use-module (ice-9 format)
  #:use-module (navigisto buffer)
  #:use-module (navigisto json)
  #:use-module (navigisto render)
  #:use-module (navigisto wire)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:export (<engine>
            make-engine
            engine?
            engine-name
            engine-capabilities
            engine-capability?
            register-engine!
            find-engine
            engine-list
            engine-names
            engine-start
            <session>
            session?
            session-engine
            session-wire
            session-buffer
            session-navigate!
            session-reload!
            session-back!
            session-forward!
            session-execute!
            session-close!
            page
            page?
            page-url
            page-title
            page-html
            decode-page))

;;; ---- What an engine hands back ----------------------------------------------

(define-record-type <page>
  (make-page url title html)
  page?
  (url page-url)
  (title page-title)
  (html page-html))

(define (field object key)
  "Return the string KEY names in OBJECT, or #f when it names nothing."
  (let ((value (json-ref* object key #f)))
    (and (string? value) value)))

(define (decode-page value)
  "Return the page VALUE an engine replied with.

A reply that gave no HTML is a reply that drew nothing, and the page it
becomes says so rather than being an empty page a person would think
loaded: a browser that drew a blank window on a failed reply would be one
that looked broken for a reason nobody could see."
  (cond ((page? value) value)
        ((not (json-object? value))
         (make-page #f #f "<p>The engine gave no page.</p>"))
        (else
          (make-page (field value 'url)
                     (field value 'title)
                     (or (field value 'html)
                       "<p>The engine gave no page.</p>")))))

;;; ---- Engines ----------------------------------------------------------------

(define-record-type <engine>
  (make-engine name capabilities connect)
  engine?
  (name engine-name)
  (capabilities engine-capabilities)
  (connect engine-connect))

(define *engines* '())

(define (register-engine! engine)
  "Add ENGINE to the engines the browser can be asked to draw with."
  (set! *engines* (cons engine (delq (find-engine (engine-name engine))
                                     *engines*)))
  engine)

(define (find-engine name)
  "Return the engine NAME, or #f when there is no such engine."
  (find (lambda (engine) (eq? (engine-name engine) name)) *engines*))

(define (engine-list)
  "Return every engine the browser has, in the order they were added."
  (reverse *engines*))

(define (engine-names)
  "Return the names of the engines the browser has."
  (map engine-name (engine-list)))

(define (engine-capability? engine capability)
  "Return #t when ENGINE can do CAPABILITY.

A browser that asked an engine for a screenshot it cannot take would fail
where a person asked for it, so what an engine cannot do is asked about
before it is asked for rather than after."
  (not (not (memq capability (engine-capabilities engine)))))

;;; ---- Sessions ---------------------------------------------------------------

(define-record-type <session>
  (make-session engine wire buffer)
  session?
  (engine session-engine)
  (wire session-wire)
  (buffer session-buffer))

(define (refusing-wire reason)
  "Return a wire that refuses every request with REASON.

A browser whose engine could not start still answers a page, because a
person who is told why can install the engine or choose another one,
and a person who is shown a backtrace cannot."
  (let ((replies '()))
    (make-wire
     #:write-line
     (lambda (line)
       (let* ((request (json-read line))
              (id (json-ref* request 'id 0)))
         (set! replies
               (append replies
                       (list (json-write (list (cons 'id id)
                                               (cons 'ok #f)
                                               (cons 'error reason)))))))
       line)
     #:read-line
     (lambda ()
       (let ((line (if (null? replies)
                     "{\"ok\":false,\"error\":\"closed\"}"
                     (car replies))))
         (set! replies (cdr replies))
         line))
     #:close (lambda () #t))))

(define (session-open! engine)
  "Return a session on ENGINE, which is what a page is browsed in.

An engine that cannot start is a session with a wire that refuses,
rather than an error, which is what makes `--render' of a page no
engine on this computer can draw print a page that says so.  The reason
is the error's whole list, so that a missing host and a refused socket
are two different messages and not one #f."
  (let ((wire (catch #t
                     (lambda () ((engine-connect engine)))
                     (lambda (key . args)
                       (refusing-wire
                        (format #f "The engine ~a could not start: ~a"
                                (engine-name engine)
                                (if (null? args) key (cons key args))))))))
    (make-session engine wire
                  (make-buffer (format #f "*~a*" (engine-name engine))))))

(define (session-call! session method params)
  "Send METHOD with PARAMS on SESSION, and answer whether it worked and its value."
  (wire-call (session-wire session) method params))

(define (session-attempt! session method params)
  "Answer whether METHOD with PARAMS worked, and what it gave or why."
  (catch #t
         (lambda ()
           (call-with-values (lambda () (session-call! session method params))
             cons))
         (lambda (key . args)
           (cons #f (if (or (null? args) (not (car args)))
                      "the engine gave no reason"
                      (car args))))))

(define* (session-request! session method params #:key (width 80) (buffer #f))
  "Send METHOD with PARAMS on SESSION, draw the page, and return it.

A call that failed answers a page that says why, because a browser that
could not report a failure would be a browser that showed a blank window
and no reason for it.  The page is drawn here and not by `page-buffer!',
so that a navigate, a reload and a back are one drawing rather than
three, and so that a buffer is never filled with a page's source."
  (let* ((buffer (or buffer (session-buffer session)))
         (attempt (session-attempt! session method params))
         (ok? (car attempt))
         (value (cdr attempt))
         (drawn (if ok?
                  (decode-page value)
                  (make-page #f #f
                             (format #f
                                     "<p>The engine could not draw ~a: ~a</p>"
                                     (or (json-ref* params 'url #f)
                                       "the page")
                                     (or value
                                       "it gave no reason"))))))
    (render-into-buffer! buffer (page-html drawn)
                         #:width width
                         #:base-url (or (page-url drawn) ""))
    (buffer-local! buffer 'navigisto-url
                   (page-url drawn))
    (buffer-local! buffer 'navigisto-title
                   (page-title drawn))
    (buffer-local! buffer 'navigisto-source
                   (page-html drawn))
    drawn))

(define* (session-navigate! session url #:key (width 80) (buffer #f))
  "Fetch URL in SESSION, draw it, and return the page.

The page is drawn as it arrives and not when it is scrolled to, because a
browser whose first window is empty until a key is pressed is a browser
that looks broken to the person who opened it."
  (session-request! session "navigate"
                    (list (cons 'url url) (cons 'width width))
                    #:width width #:buffer buffer))

(define* (session-reload! session #:key (width 80) (buffer #f))
  "Fetch the page SESSION holds again, and return the page."
  (session-request! session "reload" (list (cons 'width width))
                    #:width width #:buffer buffer))

(define* (session-back! session #:key (width 80) (buffer #f))
  "Go back in SESSION's history, and return the page."
  (session-request! session "back" '() #:width width #:buffer buffer))

(define* (session-forward! session #:key (width 80) (buffer #f))
  "Go forward in SESSION's history, and return the page."
  (session-request! session "forward" '() #:width width #:buffer buffer))

(define (session-execute! session script)
  "Run SCRIPT in SESSION's page, and answer whether it worked and its value."
  (session-call! session "execute" (list (cons 'script script))))

(define (session-close! session)
  "Close SESSION, and return #f."
  (wire-close! (session-wire session))
  #f)

(define* (engine-start name #:key (width 80))
  "Return a session on the engine NAME, or #f when there is no such engine."
  (let ((engine (find-engine name)))
    (and engine (session-open! engine))))
