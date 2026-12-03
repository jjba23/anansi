;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Integration tests for (navigisto browse): a page browsed from a file,
;;; through the seam and the renderer and the buffer, and the keys that
;;; read it.
;;;
;;; What matters is that a browsed page is a page and not the HTML it was
;;; drawn from: a browser whose window showed its source would be a browser
;;; that nobody could read a page in, and every key on a page -- RET, TAB,
;;; `w' and the link numbers -- would be dead on a page of tags.

;;; Code:

(define-module (veritas unit browse-spec)
  #:use-module (ice-9 textual-ports)
  #:use-module (navigisto browse)
  #:use-module (navigisto buffer)
  #:use-module (navigisto command)
  #:use-module (navigisto engine)
  #:use-module (navigisto init)
  #:use-module (navigisto render)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (veritas veritas)
  #:export (spec))

(define one-path "/tmp/navigisto-browse-spec-one.html")
(define two-path "/tmp/navigisto-browse-spec-two.html")

(define (write-page path title link href)
  (call-with-output-file path
                         (lambda (port)
                           (display
                            (string-append
                             "<!doctype html><html><head><title>" title "</title></head>"
                             "<body><h1>" title "</h1>"
                             "<p>Words of " title ".</p>"
                             "<p><a href=\"" href "\">" link "</a></p>"
                             "</body></html>")
                            port))))

(define (file-url path)
  (string-append "file://" path))

(define (contains? text needle)
  (not (not (string-contains text needle))))

(define (setup-pages!)
  (write-page one-path "One" "Two" two-path)
  (write-page two-path "Two" "One" one-path))

(define browse-test-suite
  (suite "browse test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Browsed Page Is A Page And Not Its Source"
      (setup-pages!)
      (init-browser!)
      ;; A file is browsed with the file engine, which is the engine a
      ;; local URL is opened with: the test is about the seam and the
      ;; renderer, not about which engine this computer happens to have.
      (browse-url one-path #:engine 'file)
      (let ((buffer (navigisto-buffer)))
        (assert-true (string? (buffer-text buffer))
          #:name "The page has text")
        (assert-equal #:expect #f
          #:got (string-contains (buffer-text buffer) "<")
          #:name "And the text is the page, not the HTML it was drawn from")
        (assert-true (contains? (buffer-text buffer) "Words of One.")
          #:name "The words of the page are drawn")
        (assert-equal #:expect "One"
          #:got (buffer-local buffer 'navigisto-title #f)
          #:name "The buffer knows the title of the page")
        (assert-equal #:expect (file-url one-path)
          #:got (buffer-local buffer 'navigisto-url #f)
          #:name "And the file it was drawn from")
        (assert-equal #:expect (list (file-url two-path)) #:got (page-links)
          #:name "The page's link is the link it has")
        (assert-equal #:expect (buffer-text buffer)
          #:got (render-text (buffer-local buffer 'navigisto-source "")
                             #:width (navigisto-width)
                             #:base-url (file-url one-path))
          #:name "The buffer is the page rendered")))

    (test "The Point Finds The Link And The Link Is Followed"
      (let* ((buffer (navigisto-buffer))
             (next (next-link-position buffer (buffer-point buffer))))
        (assert-true (number? next)
          #:name "The point finds the link")
        (assert-equal #:expect (list (file-url two-path)) #:got (page-links)
          #:name "The link is the one on the page")
        ;; The commands are run with their arguments rather than through
        ;; their interactive specifications: a test that read a link from
        ;; the minibuffer would be a test that waited on a person, and a
        ;; pipeline has nobody to type it.
        (command-execute 'navigisto-next-link buffer)
        (command-execute 'navigisto-follow-link two-path)
        (assert-equal #:expect (file-url two-path)
          #:got (buffer-local (navigisto-buffer) 'navigisto-url #f)
          #:name "Following the link draws the page it points at")
        (assert-true (contains? (buffer-text (navigisto-buffer)) "Words of Two.")
          #:name "And the page it points at is drawn")))

    (test "A History Is Kept In The Buffer"
      (command-execute 'navigisto-back (navigisto-buffer))
      (assert-equal #:expect (file-url one-path)
        #:got (buffer-local (navigisto-buffer) 'navigisto-url #f)
        #:name "Back draws the page before")
      (assert-true (contains? (buffer-text (navigisto-buffer)) "Words of One.")
        #:name "And it is drawn, not inserted as its source")
      (assert-equal #:expect #f
        #:got (string-contains (buffer-text (navigisto-buffer)) "<")
        #:name "The page before is a page too"))))

(define (spec)
  (veritas-run browse-test-suite))
