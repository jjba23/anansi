;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto render), the page as a person reads it.
;;;
;;; What matters here is the whitespace and the links: an engine's HTML is
;;; indented, and the indentation is not the page; a link is a run of text
;;; with its URL on it, and a link that lost its URL after being wrapped is
;;; a link a person cannot follow.  So the text is asserted with the
;;; source's indentation in it, and the URL is asserted on every word of a
;;; link that was wrapped.

;;; Code:

(define-module (veritas unit render-spec)
  #:use-module (navigisto buffer)
  #:use-module (navigisto dom)
  #:use-module (navigisto render)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (veritas veritas)
  #:export (spec))

(define (contains? text needle)
  (not (eq? #f (string-contains text needle))))

(define (plain html)
  "Return the text HTML is read as at width 80, with the edges trimmed."
  (string-trim-both (render-text html #:width 80)))

(define (lines-fit? text width)
  "Return #t when every line of TEXT is no wider than WIDTH."
  (every (lambda (line) (<= (string-length line) width))
         (string-split text #\newline)))

(define (link-runs runs)
  "Return the runs of RUNS that are drawn as links."
  (filter (lambda (run) (eq? 'link (run-face run))) runs))

(define (link-urls runs)
  "Return the URLs link-runs of RUNS point at, once each."
  (delete-duplicates
   (filter-map (lambda (run) (alist-ref (run-properties run) 'navigisto-url #f))
               (link-runs runs))
   string=?))

(define render-test-suite
  (suite "render test suite"
    #:shuffle? #f #:concurrent? #f
    (test "Indentation Is Not The Page"
      (assert-equal #:expect "one two"
        #:got (plain "<p>\n  one\n  two\n</p>")
        #:name "The source's spaces and newlines are not the page's"))

    (test "Two Blocks Are One Line Apart"
      (assert-equal #:expect "one\ntwo"
        #:got (plain "<p>one</p><p>two</p>")
        #:name "The line breaks of a page are its blocks, not its source")
      (assert-equal #:expect "one\ntwo"
        #:got (plain "<p>one</p>\n\n\n<p>two</p>")
        #:name "And a run of line breaks is one line break"))

    (test "The Text Always Ends With A Newline"
      (assert-true (string-suffix? "\n" (render-text "<p>one</p>"))
        #:name "The page's last line can be scrolled to"))

    (test "A Link Keeps Its URL In The Runs"
      (let ((result (call-with-values
                      (lambda ()
                        (render-dom (html->dom "<p>go <a href=\"/one\">the first</a> now</p>")
                                    #:width 80
                                    #:base-url "https://example.invalid/page"))
                      (lambda (text runs) (list text runs)))))
        (assert-true (contains? (car result) "the first")
          #:name "The link's text is on the page")
        (assert-equal #:expect '("https://example.invalid/one")
          #:got (link-urls (cadr result))
          #:name "And the link's URL is on the run that draws it")))

    (test "A Relative Link Is Joined To The Page"
      (let ((result (call-with-values
                      (lambda ()
                        (render-dom (html->dom "<a href=\"two\">two</a>")
                                    #:width 80
                                    #:base-url "https://example.invalid/one/page"))
                      (lambda (text runs) runs))))
        (assert-equal #:expect '("https://example.invalid/one/two")
          #:got (link-urls result)
          #:name "The link is resolved against the page it was found in")))

    (test "A Wrapped Link Keeps Its URL On Every Line"
      (let ((result (call-with-values
                      (lambda ()
                        (render-dom
                         (html->dom "<p><a href=\"/one/two/three/four\">one two three four</a></p>")
                         #:width 10
                         #:base-url "https://example.invalid"))
                      (lambda (text runs) (list text runs)))))
        (assert-equal #:expect '("https://example.invalid/one/two/three/four")
          #:got (link-urls (cadr result))
          #:name "The link is still one URL after it has been wrapped")
        (assert-true (lines-fit? (car result) 10)
          #:name "And no line is wider than the width")))

    (test "A Long Word Is Cut Rather Than Pushed Past The Edge"
      (let ((text (render-text "<p>https://example.invalid/a/very/long/address</p>"
                               #:width 20)))
        (assert-true (lines-fit? text 20)
          #:name "Every line of the page fits the width")))

    (test "A Heading Is Its Text"
      (assert-equal #:expect "Title" #:got (plain "<h1>Title</h1>")
        #:name "A heading is read as the words it holds"))

    (test "A List Item Is Drawn With A Marker"
      (assert-true (contains? (plain "<ul><li>one</li><li>two</li></ul>") "• one")
        #:name "An item is drawn with a bullet")
      (assert-true (contains? (plain "<ol><li>one</li></ol>") "1. one")
        #:name "An ordered item is drawn with its number"))

    (test "A Table Cell Is Drawn With A Rule"
      (assert-true (contains? (plain "<table><tr><td>a</td><td>b</td></tr></table>")
                              "| a")
        #:name "A cell is drawn with a rule before it"))

    (test "An Image Is Drawn As Its Description"
      (assert-true (contains? (plain "<img alt=\"a picture\">") "[a picture]")
        #:name "An image is drawn with its alt text"))

    (test "A Control Is Drawn With Its Words"
      (assert-true (contains? (plain "<button>Send</button>") "[Send]")
        #:name "A button is drawn with its text")
      (assert-true (contains? (plain "<input value=\"Go\">") "[Go]")
        #:name "An input is drawn with its value"))

    (test "A Page Can Be Drawn Into A Buffer"
      (let ((buffer (make-buffer 'test-rendered)))
        (render-into-buffer! buffer "<p>plain <b>bold</b></p>" #:width 80)
        (assert-true (contains? (buffer-text buffer) "bold")
          #:name "The page is in the buffer")))

    (test "A Second Page Replaces The First"
      (let ((buffer (make-buffer 'test-twice)))
        (render-into-buffer! buffer "<p>first</p>" #:width 80)
        (render-into-buffer! buffer "<p>second</p>" #:width 80)
        (assert-equal #:expect "second\n" #:got (buffer-text buffer)
          #:name "Drawing a page replaces the one before it rather than adding to it")))))

(define (spec)
  (veritas-run render-test-suite))
