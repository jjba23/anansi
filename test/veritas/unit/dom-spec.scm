;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto dom), the reader a page's markup goes
;;; through before it can be drawn.
;;;
;;; The cases that matter are the untidy ones, because the web is untidy:
;;; an unclosed paragraph, a stray close tag, an attribute with no value,
;;; a script whose text is not a page's words, and an entity written as a
;;; number.  A reader that failed on any of those would be a browser that
;;; failed on most of the web.

;;; Code:

(define-module (veritas unit dom-spec)
  #:use-module (navigisto dom)
  #:use-module (srfi srfi-13)
  #:use-module (veritas support)
  #:use-module (veritas veritas)
  #:export (spec))

(define dom-test-suite
  (suite "dom test suite"
    #:shuffle? #f #:concurrent? #f
    (test "APage Is Read Into A Tree"
      (let ((dom (html->dom "<html><body><h1>Hello</h1><p>World</p></body></html>")))
        (assert-true (element? dom)
          #:name "The answer is an element")
        (assert-equal #:expect "HelloWorld"
          #:got (string-trim-both (dom-text dom))
          #:name "The text of the page is its words")
        (assert-equal #:expect 1 #:got (length (dom-find-all dom 'h1))
          #:name "A heading is one element")
        (assert-equal #:expect "Hello"
          #:got (dom-text (dom-find dom 'h1))
          #:name "And its text is its own")))

    (test "The Title Names The Page"
      (let ((dom (html->dom
                  "<html><head><title> Navigisto </title></head><body>x</body></html>")))
        (assert-equal #:expect "Navigisto" #:got (dom-title dom)
          #:name "The title is trimmed and read")
        (assert-equal #:expect "x" #:got (string-trim-both (dom-text dom))
          #:name "And the title is not part of what the page says")))

    (test "A Page With No Title Has None"
      (assert-true (not (dom-title (html->dom "<p>no title here</p>")))
        #:name "A page that names no title answers #f"))

    (test "A Script Is Not A Page's Words"
      (let ((dom (html->dom "<p>before</p><script>var x = 1;</script><p>after</p>")))
        (assert-equal #:expect "beforeafter"
          #:got (string-trim-both (dom-text dom))
          #:name "The script's text is left out")))

    (test "An Unclosed Tag Is Closed By Its Parent"
      (let ((dom (html->dom "<div><p>one<p>two</div>")))
        (assert-equal #:expect "one"
          #:got (dom-text (car (dom-find-all dom 'p)))
          #:name "The first paragraph holds its own text")
        (assert-equal #:expect 2 #:got (length (dom-find-all dom 'p))
          #:name "And the second is a paragraph of its own")
        (assert-equal #:expect "onetwo"
          #:got (string-trim-both (dom-text dom))
          #:name "Both are on the page")))

    (test "A Stray Close Tag Closes Nothing"
      (let ((dom (html->dom "</div><p>text</p>")))
        (assert-equal #:expect "text" #:got (string-trim-both (dom-text dom))
          #:name "The page still reads")))

    (test "An Attribute Is Read With Or Without A Value"
      (let* ((dom (html->dom "<a href=\"/one\" title=Two hidden>x</a>"))
             (link (dom-find dom 'a)))
        (assert-equal #:expect "/one" #:got (dom-attribute link 'href #f)
          #:name "A quoted value is read")
        (assert-equal #:expect "Two" #:got (dom-attribute link 'title #f)
          #:name "An unquoted value is read")
        (assert-equal #:expect "" #:got (dom-attribute link 'hidden #f)
          #:name "And a value-less attribute is present as the empty string")
        (assert-true (not (dom-attribute link 'missing #f))
          #:name "A missing attribute is #f")))

    (test "A Single Quoted Attribute Is Read"
      (let* ((dom (html->dom "<div class='a b'>x</div>"))
             (div (dom-find dom 'div)))
        (assert-equal #:expect "a b" #:got (dom-attribute div 'class #f)
          #:name "A single quoted value is read with its space")))

    (test "A Void Element Has No Children"
      (let* ((dom (html->dom "<p>one<br>two</p>"))
             (p (dom-find dom 'p)))
        (assert-equal #:expect "onetwo" #:got (dom-text p)
          #:name "The break inside the paragraph is empty")
        (assert-equal #:expect 1 #:got (length (dom-find-all dom 'br))
          #:name "And it is an element of its own")
        (assert-equal #:expect 0
          #:got (length (element-children (dom-find dom 'br)))
          #:name "Nothing that follows a break is inside it")))

    (test "The Words After A Void Element Are The Parent's"
      (let* ((dom (html->dom "<p>one<img src=\"x.png\">two</p>"))
             (image (dom-find dom 'img))
             (p (dom-find dom 'p)))
        (assert-equal #:expect 0 #:got (length (element-children image))
          #:name "An image holds no text of the page's")
        (assert-equal #:expect "onetwo" #:got (dom-text p)
          #:name "And the words on either side of it are the paragraph's")))

    (test "A Row Is Closed By The Next Row"
      (let* ((dom (html->dom
                   "<table><tr><td>a</td></tr><tr style=\"height:6px\"/><tr><td>b</td></tr></table>"))
             (rows (dom-find-all dom 'tr)))
        (assert-equal #:expect 3 #:got (length rows)
          #:name "A row written with a slash HTML ignores is a row")
        (assert-equal #:expect '(tr tr tr)
          #:got (map (lambda (row) (and (element? row) (element-tag row)))
                     (element-children (dom-find dom 'table)))
          #:name "And the rows of the table are its rows, not one inside another")
        (assert-equal #:expect 2 #:got (length (dom-find-all dom 'td))
          #:name "Each cell is the cell of its own row")))

    (test "An Item Is Closed By The Next Item"
      (let ((dom (html->dom "<ul><li>one<li>two</ul>")))
        (assert-equal #:expect 2 #:got (length (dom-find-all dom 'li))
          #:name "An unclosed item ends where the next one begins")
        (assert-equal #:expect '("one" "two")
          #:got (map dom-text (dom-find-all dom 'li))
          #:name "And each holds its own words")))

    (test "A Character Reference Is Its Character"
      (assert-equal #:expect "a & b < c > d \" e ' f"
        #:got (string-trim-both (dom-text (html->dom "<p>a &amp; b &lt; c &gt; d &quot; e &#39; f</p>")))
        #:name "The six references that matter are written out")
      (assert-equal #:expect "café"
        #:got (string-trim-both (dom-text (html->dom "<p>caf&#233;</p>")))
        #:name "A decimal reference is its character")
      (assert-equal #:expect "Ω"
        #:got (string-trim-both (dom-text (html->dom "<p>&#x3a9;</p>")))
        #:name "A hexadecimal reference is its character")
      (assert-true (contains? (dom-text (html->dom "<p>&copy;</p>")) "&copy;")
        #:name "A reference this browser does not know is kept as it was"))

    (test "A Comment Is Not Part Of The Page"
      (assert-equal #:expect "text"
        #:got (string-trim-both
               (dom-text (html->dom "<!-- a comment --><p>text</p>")))
        #:name "A comment is dropped"))

    (test "A Tag Name Is Read In Any Case"
      (let ((dom (html->dom "<DIV><P>Text</P></DIV>")))
        (assert-equal #:expect "Text" #:got (string-trim-both (dom-text dom))
          #:name "The uppercased page reads as the lowercased one")
        (assert-equal #:expect "Text" #:got (dom-text (dom-find dom 'p))
          #:name "And its elements are lowercased")))

    (test "A Document Is Written Back As HTML"
      (let ((dom (html->dom "<p>one</p><a href=\"/x\">two</a>")))
        (assert-true (contains? (dom->string dom) "<p>one</p>")
          #:name "An element is written with its tag and text")
        (assert-true (contains? (dom->string dom) "href=\"/x\"")
          #:name "And its attributes are written back")))

    (test "A Page With No Markup Is Its Text"
      (assert-equal #:expect "just words"
        #:got (string-trim-both (dom-text (html->dom "just words")))
        #:name "A plain text file reads as a document of one text child"))))

(define (spec)
  (veritas-run dom-test-suite))
