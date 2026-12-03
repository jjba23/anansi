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
  #:use-module (veritas support)
  #:use-module (veritas veritas)
  #:export (spec))

(define (plain html)
  "Return the text HTML is read as at width 80, with the edges trimmed."
  (string-trim-both (render-text html #:width 80)))

(define* (drawn html #:key (width 80))
  "Return the text HTML is read as at WIDTH, without the last line break.

The edges are not trimmed: where a line starts is part of a page that is
laid out in columns, and a table that indents a cell is a table whose
indentation this asks about."
  (let ((text (render-text html #:width width)))
    (if (string-suffix? "\n" text)
      (substring text 0 (- (string-length text) 1))
      text)))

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

    (test "A Link In A Table Keeps Its URL"
      (let ((runs (call-with-values
                    (lambda ()
                      (render-dom
                       (html->dom "<table><tr><td><a href=\"/one\">the first</a></td><td>b</td></tr></table>")
                       #:width 40
                       #:base-url "https://example.invalid/page"))
                    (lambda (text runs) runs))))
        (assert-equal #:expect '("https://example.invalid/one")
          #:got (link-urls runs)
          #:name "A link laid out in a column is still a link")))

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

    (test "A Table Is Laid Out In Columns"
      (assert-equal #:expect "a      b\nlonger c"
        #:got (drawn "<table><tr><td>a</td><td>b</td></tr><tr><td>longer</td><td>c</td></tr></table>"
                     #:width 40)
        #:name "A column is as wide as the widest cell in it")
      (assert-equal #:expect "rank a title long enough to\n     wrap onto another line"
        #:got (drawn "<table><tr><td>rank</td><td>a title long enough to wrap onto another line</td></tr></table>"
                     #:width 30)
        #:name "And a cell that wraps wraps inside its column, not under it"))

    (test "A Cell Says Where Its Words Go"
      (assert-equal #:expect " 1. x\n10. y"
        #:got (drawn "<table><tr><td align=\"right\">1.</td><td>x</td></tr><tr><td align=\"right\">10.</td><td>y</td></tr></table>"
                     #:width 30)
        #:name "A cell that says `right' puts its words at the right of it"))

    (test "A Cell That Says Nothing Is Not Drawn"
      (assert-equal #:expect "b"
        #:got (drawn "<table><tr><td></td><td>b</td></tr></table>")
        #:name "An empty cell is not a column")
      (assert-equal #:expect "b"
        #:got (drawn "<table><tr><td><div class=\"arrow\"></div></td><td>b</td></tr></table>")
        #:name "And neither is a cell that holds only an icon"))

    (test "A Row With No Words Is No Line"
      (assert-equal #:expect "a\nb"
        #:got (drawn "<table><tr><td>a</td></tr><tr></tr><tr><td>b</td></tr></table>")
        #:name "The spacer a page keeps between two rows is not drawn"))

    (test "A Cell That Spans Columns Starts Where The Columns Do"
      (assert-equal #:expect "a b c\n    d"
        #:got (drawn "<table><tr><td>a</td><td>b</td><td>c</td></tr><tr><td colspan=\"2\"></td><td>d</td></tr></table>"
                     #:width 20)
        #:name "A cell written under the third column is drawn under it"))

    (test "A Spacer Image Indents The Cell Beside It"
      (assert-equal #:expect "     x\ny"
        #:got (drawn "<table><tr><td><img src=\"s.gif\" height=\"1\" width=\"40\"></td><td>x</td></tr><tr><td></td><td>y</td></tr></table>"
                     #:width 20)
        #:name "A forty pixel spacer is five columns of indent")
      (assert-equal #:expect "x"
        #:got (drawn "<table><tr><td><img src=\"s.gif\" height=\"18\" width=\"40\"></td><td>x</td></tr></table>")
        #:name "And a picture that is not a spacer is not an indent"))

    (test "A Table In A Table Is Read As It Is Written"
      (assert-equal #:expect "x\n| y"
        #:got (drawn "<table><tr><td><table><tr><td>x</td></tr></table></td><td>y</td></tr></table>")
        #:name "A page that drew itself with a table keeps its rules"))

    (test "A Cell With Two Blocks Is Two Lines"
      (assert-equal #:expect "one     b\ntwo"
        #:got (drawn "<table><tr><td><p>one</p><p>two</p></td><td>b</td></tr></table>"
                     #:width 20)
        #:name "A cell taller than a line is as tall as it is"))

    (test "A Block That Says Nothing Draws No Line"
      (assert-equal #:expect "one\ntwo"
        #:got (plain "<p>one</p><div></div><p>two</p>")
        #:name "An empty block is not a blank line")
      (assert-equal #:expect "one"
        #:got (plain "<div><div class=\"spacer\"></div></div><p>one</p>")
        #:name "A block of empty blocks says nothing at all"))

    (test "The Words After A Break Are Drawn"
      (assert-equal #:expect "one\ntwo"
        #:got (plain "<p>one<br>two</p>")
        #:name "A break ends a line and not the paragraph"))

    (test "An Image Is Drawn As Its Description"
      (assert-true (contains? (plain "<img alt=\"a picture\">") "[a picture]")
        #:name "An image is drawn with its alt text")
      (assert-equal #:expect "one two"
        #:got (plain "<p>one <img src=\"s.gif\" width=\"1\" height=\"1\"> two</p>")
        #:name "A picture nobody described is not a word of the page"))

    (test "A Link Is Not Followed By A Space"
      (assert-equal #:expect "(go)"
        #:got (plain "<p>(<a href=\"/go\">go</a>)</p>")
        #:name "The brackets of the page are the only ones drawn")
      (assert-equal #:expect "go now"
        #:got (plain "<p><a href=\"/go\">go</a> now</p>")
        #:name "And a word written after a link is still a word apart")
      (assert-equal #:expect "one two"
        #:got (plain "<p><a href=\"/one\">one</a><a href=\"/two\">two</a></p>")
        #:name "Two links written together are two words"))

    (test "A Control Is Drawn With Its Words"
      (assert-true (contains? (plain "<button>Send</button>") "[Send]")
        #:name "A button is drawn with its text")
      (assert-true (contains? (plain "<input value=\"Go\">") "[Go]")
        #:name "An input is drawn with its value")
      (assert-equal #:expect "one two"
        #:got (plain "<p>one <input type=\"hidden\" name=\"parent\" value=\"7\"> two</p>")
        #:name "A hidden field is not a part of the page a person sees"))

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
