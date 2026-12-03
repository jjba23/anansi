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
  #:use-module (navigisto prompt)
  #:use-module (navigisto render)
  #:use-module (navigisto tab)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (veritas support)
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
        #:name "The page before is a page too"))

    (test "A Search Moves The Point And Lights The Match"
      (browse-url one-path)
      (let ((buffer (navigisto-buffer)))
        (navigisto-search-step buffer 0 'forward
                               (make-prompt "I-search: " #:initial "Words"))
        (assert-true (> (buffer-point buffer) 0)
          #:name "The point moves to the match")
        (assert-equal #:expect "Words"
          #:got (buffer-substring buffer
                                  (car (navigisto-highlight))
                                  (cdr (navigisto-highlight)))
          #:name "And the match is the text the search was typed with")
        (assert-equal #:expect 5
          #:got (- (cdr (navigisto-highlight))
                   (car (navigisto-highlight)))
          #:name "The highlight is as long as what was found")
        (navigisto-highlight! #f)))

    (test "A Search Carries On At The Beginning When It Runs Off The End"
      (let* ((buffer (navigisto-buffer))
             (end (buffer-length buffer))
             (found (navigisto-find-text buffer "Words" end 'forward)))
        (assert-true (not (not found))
          #:name "A search from the end of the page finds its first match")
        (assert-equal #:expect 4 #:got found
          #:name "Which is where the page's first words are")))

    (test "A Bookmark Is A Name A URL And A File"
      (let ((config (getenv "XDG_CONFIG_HOME")))
        (dynamic-wind
          (lambda () (setenv "XDG_CONFIG_HOME" "/tmp/navigisto-browse-spec-config"))
          (lambda ()
            (bookmark-add! "One" (file-url one-path))
            (assert-equal #:expect (file-url one-path)
              #:got (bookmark-url "One")
              #:name "A bookmark answers the URL it was made of")
            (assert-true (file-readable? (bookmarks-file))
              #:name "And it is written in the settings directory")
            (bookmarks-load!)
            (assert-equal #:expect (file-url one-path)
              #:got (bookmark-url "One")
              #:name "And read back from it")
            (let* ((written (bookmarks-text))
                   (text (car written))
                   (runs (cadr written)))
              (assert-true (contains? text "One")
                #:name "The list of bookmarks holds the name")
              (assert-true (contains? text (file-url one-path))
                #:name "And the URL")
              (let ((url-run (find (lambda (run)
                                     (equal? (file-url one-path)
                                             (substring text
                                                        (run-start run)
                                                        (run-end run))))
                                   runs)))
                (assert-equal #:expect 'link
                  #:got (and url-run (run-face url-run))
                  #:name "Which is drawn as a link"))))
          (lambda ()
            (setenv "XDG_CONFIG_HOME" config)))))

    (test "Help Is A Buffer Beside The Page"
      (browse-url one-path)
      (navigisto-frame! (make-window (navigisto-buffer)))
      (navigisto-selected-window! #f)
      (command-execute 'navigisto-describe-command "navigisto-reload")
      (assert-equal #:expect 2 #:got (length (window-list (navigisto-frame)))
        #:name "The help is shown in a window of its own")
      (assert-true (not (not (find-buffer '*help*)))
        #:name "In a buffer called *help*")
      (assert-true (contains? (buffer-text (find-buffer '*help*)) "navigisto-reload")
        #:name "Which says what the command does")
      (assert-equal #:expect 'navigisto-mode
        #:got (buffer-major-mode (navigisto-current-buffer))
        #:name "And the page is still the buffer the point is in"))

    (test "A Key Is Described By The Command It Runs"
      (command-execute 'navigisto-describe-key "C-x C-f")
      (assert-true (contains? (buffer-text (find-buffer '*help*))
                              "navigisto-find-url")
        #:name "The key names the command it runs")
      (navigisto-frame! #f)
      (navigisto-selected-window! #f))
    (test "A History Is The Tab's And Not The Engine's"
      (setup-pages!)
      (for-each kill-buffer (buffer-list))
      (tab-reset!)
      (browse-url one-path)
      (command-execute 'navigisto-follow-link two-path)
      (let ((buffer (navigisto-current-buffer)))
        (assert-equal #:expect 2 #:got (length (navigisto-history-entries buffer))
          #:name "Two pages read are two pages of history")
        (command-execute 'navigisto-back #f)
        (assert-equal #:expect (file-url one-path)
          #:got (buffer-local (navigisto-current-buffer) 'navigisto-url #f)
          #:name "Back draws the page before")
        (assert-true (contains? (buffer-text (navigisto-current-buffer))
                                "Words of One.")
          #:name "Which is the page that was read, not fetched again")
        (command-execute 'navigisto-forward #f)
        (assert-equal #:expect (file-url two-path)
          #:got (buffer-local (navigisto-current-buffer) 'navigisto-url #f)
          #:name "And forward draws the page after")))

    (test "A New Tab Has A History Of Its Own"
      (setup-pages!)
      (for-each kill-buffer (buffer-list))
      (tab-reset!)
      (browse-url one-path)
      (let ((first (navigisto-current-tab)))
        (command-execute 'navigisto-new-tab two-path)
        (let ((second (navigisto-current-tab)))
          (assert-true (not (eq? first second))
            #:name "The new tab is another tab")
          (assert-equal #:expect first #:got (tab-parent second)
            #:name "Which hangs from the page it was opened from")
          (assert-equal #:expect 1
            #:got (length (navigisto-history-entries
                           (navigisto-current-buffer)))
            #:name "And its history is its own")
          (command-execute 'navigisto-select-tab first)
          (assert-equal #:expect (file-url one-path)
            #:got (buffer-local (navigisto-current-buffer) 'navigisto-url #f)
            #:name "Going back to the first tab reads the page it was on")
          (assert-equal #:expect 0
            #:got (navigisto-history-index (navigisto-current-buffer))
            #:name "At the page it was left at, which is its first"))))))

(define (spec)
  (veritas-run browse-test-suite))
