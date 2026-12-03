;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto gui), the frame drawn in a window.
;;;
;;; The case that matters is the one the terminal drawing died on: a
;;; rectangle is `(window x y width height)', and a drawing that matched
;;; `(x y width height)' failed on the first frame.  So every frame here is
;;; built from its rectangles and read back out of the display list.
;;;
;;; Two things are asserted that a terminal could not: that a face reaches
;;; the window as a colour, because a window cannot read an escape sequence,
;;; and that the loop answers a prefix key by waiting for the next one, which
;;; is what makes `C-x C-c' one command and not two.
;;;
;;; The page is browsed from a file, because the file engine needs nothing
;;; installed: a test of the drawing that needed Chrome would be a test that
;;; skipped on the computers a browser is most useful on.

;;; Code:

(define-module (veritas unit gui-spec)
  #:use-module (ice-9 format)
  #:use-module (navigisto browse)
  #:use-module (navigisto buffer)
  #:use-module (navigisto command)
  #:use-module (navigisto gui)
  #:use-module (navigisto keymap)
  #:use-module (navigisto init)
  #:use-module (navigisto theme)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (veritas support)
  #:use-module (veritas veritas)
  #:export (spec))

(define page-path "/tmp/navigisto-gui-spec.html")
(define second-path "/tmp/navigisto-gui-spec-two.html")

;;; ---- The page the tests draw -------------------------------------------------

(define (browse-page)
  "Browse the page the tests draw, and return the buffer it was drawn in."
  (write-file-string
   page-path
   (string-append
    "<!doctype html><html><head><title>Drawn</title></head><body>"
    "<p>Words and a <a href=\"navigisto-gui-spec-two.html\">link</a></p>"
    "<p>second line</p>"
    "</body></html>"))
  (init-browser! #:engine 'file)
  (browse-url page-path)
  (navigisto-selected-window! #f)
  (navigisto-tabs-visible! #f)
  (navigisto-buffer))

;;; ---- Reading a display list back --------------------------------------------

(define (entries ops)
  "Return the entries of the display list OPS as a list."
  (vector->list ops))

(define (entries-of-kind ops kind)
  "Return the entries of OPS that are of KIND."
  (filter (lambda (entry) (equal? kind (alist-ref entry 'kind "")))
          (entries ops)))

(define (entry-text entry)
  "Return the text an entry of the display list draws."
  (string-join (map (lambda (run) (alist-ref run 'text ""))
                    (vector->list (alist-ref entry 'runs #())))
               ""))

(define (drawn-text ops)
  "Return every line of the display list OPS, as a list of strings."
  (map entry-text (entries-of-kind ops "text")))

(define (run-of entry text)
  "Return the run of ENTRY that draws TEXT, or #f.

A run is looked for by what it holds rather than by what it is, because the
renderer puts the space before a link in the link's own run: a link is ` link'
in the runs and `link' in the page."
  (find (lambda (run) (contains? (alist-ref run 'text "") text))
        (vector->list (alist-ref entry 'runs #()))))

(define (row-entry ops row)
  "Return the last entry of OPS whose row is ROW, or #f."
  (find (lambda (entry) (equal? row (alist-ref entry 'row #f)))
        (reverse (entries-of-kind ops "text"))))

;;; ---- Events, as the window would have sent them ------------------------------

(define (key-event key)
  (list (cons 'event "key") (cons 'key key)))

(define (mouse-event col row)
  (list (cons 'event "mouse") (cons 'button 1) (cons 'col col) (cons 'row row)))

(define (paste-event text)
  (list (cons 'event "paste") (cons 'text text)))

(define (close-event)
  (list (cons 'event "close")))

(define gui-test-suite
  (suite "gui test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Page Is Drawn As Lines Of Runs"
      (browse-page)
      (let ((ops (gui-ops #:cols 40 #:rows 10 #:message "")))
        (assert-equal #:expect '("Words and a link" "second line")
          #:got (take (drawn-text ops) 2)
          #:name "The page's lines are the lines that are drawn")
        (assert-equal #:expect '(0 1)
          #:got (map (lambda (entry) (alist-ref entry 'row 0))
                     (take (entries-of-kind ops "text") 2))
          #:name "And they are drawn on the rows the window has")))

    (test "A Face Reaches The Window As A Colour"
      (let* ((ops (gui-ops #:cols 40 #:rows 10))
             (line (car (entries-of-kind ops "text")))
             (link (run-of line "link"))
             (words (run-of line "Words")))
        (assert-true (not (not link))
          #:name "The link is a run of its own")
        (assert-equal #:expect (theme-color 'blue)
          #:got (alist-ref link 'foreground "")
          #:name "A link is drawn in the colour its face names")
        (assert-true (alist-ref link 'underline #f)
          #:name "And underlined, as the face says")
        (assert-equal #:expect (theme-foreground)
          #:got (alist-ref words 'foreground "")
          #:name "Text with no face is drawn in the page's colour")))

    (test "The Point Is Drawn As A Caret In Its Cell"
      (let ((buffer (browse-page)))
        (buffer-point! buffer 2)
        (let* ((ops (gui-ops #:cols 40 #:rows 10))
               (caret (car (entries-of-kind ops "caret"))))
          (assert-true (not (null? (entries-of-kind ops "caret")))
            #:name "The point is drawn")
          (assert-equal #:expect '(2 . 0)
            #:got (cons (alist-ref caret 'col -1)
                        (alist-ref caret 'row -1))
            #:name "At the column and the row of the point"))))

    (test "A Window Says Which Page It Shows"
      (let* ((ops (gui-ops #:cols 100 #:rows 10))
             (mode-line (row-entry ops 7)))
        (assert-true (not (not mode-line))
          #:name "The mode line is the last row of the window")
        (assert-true (contains? (entry-text mode-line) "navigisto-mode")
          #:name "And it says the mode the page is read in")
        (assert-true (contains? (entry-text mode-line) "gui-spec.html")
          #:name "And the URL of the page it is under")))

    (test "The Echo Area Is The Last Row Of The Frame"
      (let* ((ops (gui-ops #:cols 40 #:rows 10 #:message "copied the URL"))
             (echo (row-entry ops 9)))
        (assert-equal #:expect "copied the URL" #:got (entry-text echo)
          #:name "What the browser says is what it draws")
        (assert-equal #:expect 9 #:got (alist-ref echo 'row -1)
          #:name "On the bottom row of the frame")))

    (test "The Minibuffer Is Asked In The Echo Area"
      (let* ((ops (gui-ops #:cols 40 #:rows 10 #:message ""
                           #:minibuffer (list (cons 'prompt "Open URL: ")
                                              (cons 'text "https://one")
                                              (cons 'point 7))))
             (echo (row-entry ops 9))
             (caret (find (lambda (entry) (= 9 (alist-ref entry 'row -1)))
                          (entries-of-kind ops "caret"))))
        (assert-true (contains? (entry-text echo) "Open URL:")
          #:name "The prompt is drawn where the echo area was")
        (assert-true (contains? (entry-text echo) "https://one")
          #:name "With what has been typed so far")
        (assert-equal #:expect (+ (string-length "Open URL: ") 1 7)
          #:got (alist-ref caret 'col -1)
          #:name "And the caret is where the next character goes")))

    (test "A Split Frame Is Drawn Twice"
      (let* ((buffer (browse-page))
             (tree (window-split (make-window buffer) 'horizontal))
             (ops (gui-ops #:frame tree #:cols 40 #:rows 10))
             (pages (filter (lambda (text) (equal? text "Words and a link"))
                            (drawn-text ops))))
        (assert-equal #:expect 2 #:got (length pages)
          #:name "The page is drawn in both windows")))

    (test "A Resize Reads The Page Again At Its Width"
      (browse-page)
      (navigisto-width! 80)
      (navigisto-height! 40)
      (gui-resize! 20 12)
      (assert-equal #:expect 19 #:got (navigisto-width)
        #:name "The page is wrapped at the width the window has")
      (assert-true (<= (apply max (map string-length
                                       (buffer-lines (navigisto-buffer))))
                       (navigisto-width))
        #:name "And no line is wider than that")
      (assert-equal #:expect 12 #:got (navigisto-height)
        #:name "The frame is as tall as the window says"))

    (test "A Prefix Key Waits For The Key After It"
      (browse-page)
      (navigisto-height! 10)
      (assert-equal #:expect 'quit
        #:got (with-events (list (key-event "C-x")
                                 (key-event "C-c")
                                 (close-event))
                           gui-loop)
        #:name "C-x C-c quits the way its binding says")
      (assert-equal #:expect 'quit
        #:got (with-events (list (key-event "C-x") (close-event))
                           gui-loop)
        #:name "And C-x alone runs nothing at all"))

    (test "The Loop Answers The Keys The Keymaps Name"
      (browse-page)
      (navigisto-height! 10)
      (with-events (list (key-event "C-n") (close-event)) gui-loop)
      (assert-equal #:expect 2
        #:got (buffer-line-number (navigisto-buffer)
                                  (buffer-point (navigisto-buffer)))
        #:name "C-n moves the point a line down the page"))

    (test "A Click Puts The Point Where The Page Was Clicked"
      (let ((buffer (browse-page)))
        (navigisto-height! 10)
        (gui-click! (mouse-event 3 1))
        (assert-equal #:expect 2
          #:got (buffer-line-number buffer (buffer-point buffer))
          #:name "A click on the second row is a click on the second line")
        (assert-equal #:expect 3
          #:got (- (buffer-point buffer)
                   (buffer-line-start buffer (buffer-point buffer)))
          #:name "At the column that was clicked")))

    (test "A Wheel Scrolls The Page And Stops At Its End"
      (browse-page)
      (navigisto-height! 10)
      (gui-scroll! 1)
      (assert-equal #:expect 1
        #:got (window-start (navigisto-selected-window))
        #:name "A page shorter than its window does not scroll")
      (let ((buffer (navigisto-buffer)))
        (buffer-insert-runs buffer
                            (string-join (map (lambda (line)
                                                (format #f "line ~a" line))
                                              (iota 60))
                                         "\n")
                            '())
        (gui-scroll! 1)
        (assert-true (> (window-start (navigisto-selected-window)) 1)
          #:name "A page longer than its window does")))

    (test "A Key Follows The Link It Names"
      (browse-page)
      (write-file-string
       second-path
       "<html><head><title>Second</title></head><body><p>It was followed.</p></body></html>")
      (navigisto-height! 10)
      ;; TAB moves the point to the next link and RET follows the link at
      ;; the point, which is the whole of what those two keys are.
      (with-events (list (key-event "TAB") (key-event "<return>") (close-event))
                   gui-loop)
      (assert-equal #:expect (string-append "file://" second-path)
        #:got (buffer-local (navigisto-buffer) 'navigisto-url #f)
        #:name "The page that was followed is the page that is drawn")
      (assert-true (contains? (buffer-text (navigisto-buffer)) "It was followed.")
        #:name "And its words are on the page"))

    (test "The Minibuffer Reads A Line And Edits It"
      (browse-page)
      (assert-equal #:expect "ac"
        #:got (with-events (list (key-event "a") (key-event "b")
                                 (key-event "DEL") (key-event "c")
                                 (key-event "<return>"))
                           (lambda () (gui-read-from-minibuffer "Test: ")))
        #:name "What was typed, with the character DEL removed, is the answer")
      (assert-equal #:expect #f
        #:got (with-events (list (key-event "a") (key-event "C-g"))
                           (lambda () (gui-read-from-minibuffer "Test: ")))
        #:name "And C-g answers nothing, which is a person who quit")
      (assert-equal #:expect #f
        #:got (with-events (list (key-event "a") (close-event))
                           (lambda () (gui-read-from-minibuffer "Test: ")))
        #:name "As does a window that was closed while the prompt was open"))

    (test "A Search Is Drawn In The Face Of A Match"
      (browse-page)
      (navigisto-highlight! (cons 12 16))
      (dynamic-wind
        (lambda () #f)
        (lambda ()
          (let* ((ops (gui-ops #:cols 60 #:rows 10))
                 (match (find (lambda (entry)
                                (and (equal? "text" (alist-ref entry 'kind ""))
                                  (run-of entry "link")))
                              (entries ops)))
                 (run (run-of match "link")))
            (assert-true (not (not run))
              #:name "What the search found is drawn")
            (assert-equal #:expect (theme-color 'yellow)
              #:got (alist-ref run 'background "")
              #:name "In the background the isearch face names")
            (assert-equal #:expect (theme-color 'black)
              #:got (alist-ref run 'foreground "")
              #:name "And in its colour, because a match is a face")))
        (lambda () (navigisto-highlight! #f))))

    (test "A Paste Arrives As An Event And Is Typed Where The Point Is"
      (browse-page)
      (assert-equal #:expect "ac pasted"
        #:got (with-events (list (key-event "a") (key-event "c")
                                 (paste-event " pasted")
                                 (key-event "<return>"))
                           (lambda () (gui-read-from-minibuffer "Test: ")))
        #:name "What the clipboard held is inserted at the point"))

    (test "A Command That Fails Is A Message And Not The End"
      (browse-page)
      (register-command! 'gui-test-fails
                         (lambda () (error "deliberately broken"))
                         #:documentation "A command that fails, for a test."
                         #:interactive (lambda () '()))
      (define-key! global-map (kbd "C-c z") 'gui-test-fails)
      (navigisto-message "")
      (assert-equal #:expect 'quit
        #:got (with-events (list (key-event "C-c") (key-event "z")
                                 (close-event))
                           gui-loop)
        #:name "The loop reads keys after a command that failed")
      (assert-true (contains? (navigisto-message) "deliberately broken")
        #:name "And what the command said is in the echo area"))

    (test "A Prefix Key Says It Is Waiting For One More"
      (browse-page)
      (navigisto-message "")
      (with-events (list (key-event "C-x") (close-event)) gui-loop)
      (assert-equal #:expect "C-x-" #:got (navigisto-message)
        #:name "A key that is a prefix is drawn as the prefix it is"))

    (test "A Wheel Scrolls The Window It Is Over"
      (let ((buffer (browse-page)))
        (navigisto-frame! (window-split (make-window buffer) 'horizontal))
        (navigisto-selected-window! #f)
        ;; The frame is 100 cells wide, so a wheel 60 cells in is over the
        ;; second of two windows 49 wide with a separator between them.
        (gui-resize! 100 32)
        (let ((first (navigisto-selected-window)))
          (gui-select-window-at! 60 1)
          (assert-true (not (eq? first (navigisto-selected-window)))
            #:name "A wheel over the second window selects it"))))

    (test "The Window Is Named For The Page It Shows"
      (browse-page)
      (assert-true (contains? (gui-title!) "Drawn")
        #:name "The title of the page names the window"))

    (test "A Zoom Asks For The Face To Be Measured Again"
      (let ((asked '()))
        (parameterize ((*zoom-writer* (lambda (size) (set! asked (cons size asked)))))
          (navigisto-zoom! 18)
          (assert-equal #:expect '(18) #:got asked
            #:name "The window is told the size the page is drawn at")
          (assert-equal #:expect 18 #:got (theme-font-size)
            #:name "And the theme remembers it")
          (navigisto-zoom! 3)
          (assert-equal #:expect 6 #:got (theme-font-size)
            #:name "A size nobody could read is clamped")
          (command-execute 'navigisto-zoom-reset)
          (assert-equal #:expect (theme-font-size-default) #:got (theme-font-size)
            #:name "And the reset goes back to the size it started at"))))))

(test "A Panel Of Tabs Is Drawn Down The Left"
  (browse-page)
  (navigisto-tabs-visible! #t)
  (let* ((ops (gui-ops #:cols 100 #:rows 12))
         (panel (gui-panel-width 100))
         (rows (filter (lambda (entry)
                         (and (equal? "text" (alist-ref entry 'kind ""))
                           (< (alist-ref entry 'col 99) panel)))
                       (entries ops))))
    (assert-equal #:expect 24 #:got panel
      #:name "The panel is as wide as the browser says")
    (assert-true (> (length rows) 0)
      #:name "And its rows are drawn")
    (assert-true (any (lambda (entry) (contains? (entry-text entry) "├─"))
                      rows)
      #:name "With a branch for a tab that has children")
    (assert-equal #:expect '(25 74 10)
      #:got (gui-page-area)
      #:name "And the page starts after the panel")
    (navigisto-tabs-visible! #f)))

(test "Hiding The Tabs Gives The Page Their Columns"
  (browse-page)
  (navigisto-tabs-visible! #t)
  (let ((shown (gui-page-area)))
    (navigisto-tabs-visible! #f)
    (let ((hidden (gui-page-area)))
      (assert-equal #:expect 0 #:got (gui-panel-width 100)
        #:name "A hidden panel takes no columns")
      (assert-true (> (cadr hidden) (cadr shown))
        #:name "And the page is wider for it"))))

(test "A Tab Opened In A New Tab Is A Child Of This One"
  (let ((parent (navigisto-current-tab)))
    (command-execute 'navigisto-new-tab #f)
    (let ((child (navigisto-current-tab)))
      (assert-true (not (eq? parent child))
        #:name "The new tab is another tab")
      (assert-equal #:expect parent #:got (tab-parent child)
        #:name "And it hangs from the tab it was opened in")
      (assert-equal #:expect (tab-buffer child)
        #:got (navigisto-current-buffer)
        #:name "With its buffer in the window the point is in")
      (command-execute 'navigisto-close-tab)
      (assert-equal #:expect 1 #:got (length (tab-list))
        #:name "Closing it leaves the tab it came from"))))

(test "A Click On The Panel Reads The Tab It Names"
  (browse-page)
  (navigisto-tabs-visible! #t)
  (gui-resize! 100 32)
  (command-execute 'navigisto-new-tab #f)
  (command-execute 'navigisto-new-tab #f)
  (let ((last (navigisto-current-tab)))
    (gui-select-tab-at! 0)
    (assert-true (not (eq? last (navigisto-current-tab)))
      #:name "A click on the first row reads the first tab")
    (assert-equal #:expect (tab-buffer last)
      #:got (buffer-local (tab-buffer last) 'navigisto-window-start 1)
      #:name "And each tab keeps where it was read")
    (navigisto-tabs-visible! #f)))

(test "The Page Is Drawn Beside The Panel And Not Under It"
  (browse-page)
  (navigisto-tabs-visible! #t)
  (let* ((ops (gui-ops #:cols 100 #:rows 12))
         (page-x (car (gui-page-area)))
         (page (find (lambda (entry)
                       (and (equal? "text" (alist-ref entry 'kind ""))
                         (contains? (entry-text entry) "Words and a link")))
                     (entries ops))))
    (assert-equal #:expect page-x #:got (alist-ref page 'col -1)
      #:name "A line of the page starts where the page starts")
    (navigisto-tabs-visible! #f)))

(define (spec)
  (veritas-run gui-test-suite))
