;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A file engine draws what is on this computer, which is what makes the
;;; browser useful with no engine installed: a README, an HTML page from a
;;; build, a notes file.  It is deliberately not a fourth engine protocol;
;;; it is a fourth way to get the same page, and the browser above it
;;; cannot tell the difference, which is the point of the seam.
;;;
;;; A URL that is `file:///tmp/page.html' and a path that is
;;; `/tmp/page.html' both draw the same file, because a person who typed
;;; the second meant the first.

;;; Code:

(define-module (navigisto engines file)
  #:use-module (ice-9 format)
  #:use-module (navigisto engine)
  #:use-module (navigisto json)
  #:use-module (navigisto util)
  #:use-module (navigisto wire)
  #:use-module (srfi srfi-13)
  #:export (make-file-engine
            file-url-path))

(define (file-url-path url)
  "Return the path URL names on this computer.

`file:///tmp/page.html' is `/tmp/page.html', `~/notes.org' is the notes
in the home directory, and a URL that is not a file is #f: an engine that
tried to read `https://example.invalid' as a path would be an engine that
read a page's address as a file name."
  (cond ((not (string? url)) #f)
        ((string-prefix? "file://" url) (substring url 7 (string-length url)))
        ((string-prefix? "file:" url) (substring url 5 (string-length url)))
        ((string-contains url "://") #f)
        ((string-prefix? "~/" url)
         (string-append (home-directory) "/" (substring url 2 (string-length url))))
        (else url)))

(define (file-title path html)
  "Return the title a file is drawn with: its <title>, or its file name."
  (let ((match (string-contains html "<title>")))
    (if match
      (let ((start (+ match 7))
            (end (string-contains html "</title>")))
        (if end (string-trim-both (substring html start end)) path))
      path)))

(define* (make-file-engine #:key (scheme "text"))
  "Return the engine that draws files on this computer.

A file that cannot be read is reported as a page that says so rather than
as an error the browser raises, because a browser that quit when a link
was broken would be a browser that could not be pointed at the web."
  (define (page-for url)
    (let* ((path (file-url-path url))
           (html (and path (file-readable? path) (read-file-string path))))
      (if html
        (list (cons 'url url)
              (cons 'title (file-title path html))
              (cons 'html html))
        (list (cons 'url url)
              (cons 'title "Not found")
              (cons 'html
                    (format #f "<p>No file at ~a.</p>" (or path url)))))))
  (let ((history '()) (position -1))
    (define (current)
      (and (< -1 position (length history)) (list-ref history position)))
    (define (answer request)
      (let* ((id (json-ref* request 'id 0))
             (method (json-ref* request 'method "navigate"))
             (params (json-ref* request 'params '()))
             (url (json-ref* params 'url #f)))
        (list (cons 'id id) (cons 'ok #t)
              (cons 'value
                    (case (string->symbol method)
                      ((navigate)
                       (let ((page (page-for url)))
                         (set! history (append history (list page)))
                         (set! position (1- (length history)))
                         page))
                      ((reload) (or (current) (page-for url)))
                      ((back)
                       (if (> position 0)
                         (begin (set! position (1- position)) (current))
                         (current)))
                      ((forward)
                       (if (< position (1- (length history)))
                         (begin (set! position (1+ position)) (current))
                         (current)))
                      ((title)
                       (let ((path (file-url-path url)))
                         (file-title path (if (and path (file-readable? path))
                                            (read-file-string path)
                                            ""))))
                      (else
                        (list (cons 'url url)
                              (cons 'title "Unsupported")
                              (cons 'html
                                    (format #f "<p>This engine cannot ~a.</p>"
                                            method)))))))))
    (make-engine 'file
                 '(navigate reload back forward title)
                 (lambda ()
                   (call-with-values (lambda () (wire-pair answer))
                     (lambda (client server) client))))))
