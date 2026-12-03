;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto util), the helpers everything else builds
;;; on: the strings an engine answers with, the alists a protocol produced,
;;; and the URLs a page's links are joined against.
;;;
;;; The cases that matter are the ones that open the wrong page.  A link
;;; that is joined against the wrong base is a page a person did not ask
;;; for and cannot tell from the one they did, so the fragment, the query,
;;; the absolute path and the relative path each have a case of their own.

;;; Code:

(define-module (veritas unit util-spec)
  #:use-module (navigisto util)
  #:use-module (veritas veritas)
  #:export (spec))

(define util-test-suite
  (suite "util test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Page Is Split At Its Newlines"
      (assert-equal #:expect '("one" "" "two")
        #:got (string-split-lines "one\n\ntwo")
        #:name "An empty line between two is a line")
      (assert-equal #:expect "one\n\ntwo"
        #:got (string-join-lines '("one" "" "two"))
        #:name "And the lines are joined back into the page"))

    (test "A Line Is Padded And Cut To A Width"
      (assert-equal #:expect "ab   " #:got (pad-string "ab" 5)
        #:name "A short line is padded with spaces")
      (assert-equal #:expect "abc" #:got (pad-string "abcdef" 3)
        #:name "A long line is cut to the width")
      (assert-equal #:expect "ab" #:got (truncate-string "abcd" 2)
        #:name "A truncated line is cut to the width"))

    (test "A Needle Is Found, And Its Absence Is Not Found"
      (assert-true (string-contains? "navigisto" "gist")
        #:name "A needle inside a word is found")
      (assert-true (not (string-contains? "navigisto" "browser"))
        #:name "A missing needle is not"))

    (test "A Replacement Is Literal"
      (assert-equal #:expect "a-b-c"
        #:got (string-replace-all "a.b.c" "." "-")
        #:name "Every occurrence is replaced")
      (assert-equal #:expect "a.b"
        #:got (string-replace-all "a.b" "*" "-")
        #:name "A full stop in the needle is a full stop, not any character"))

    (test "An Alist Is Read By Value"
      (assert-equal #:expect 7 #:got (alist-ref '((a . 1) (b . 7)) 'b #f)
        #:name "A key is found")
      (assert-equal #:expect 'none #:got (alist-ref '((a . 1)) 'b 'none)
        #:name "A missing key answers the default")
      (assert-equal #:expect 'none #:got (alist-ref '((a . 1)) "a" 'none)
        #:name "A string and a symbol of one spelling are different keys"))

    (test "Setting A Key Leaves The Alist It Was Given Alone"
      (let ((before '((a . 1) (b . 2))))
        (let ((after (alist-set before 'b 3)))
          (assert-equal #:expect 3 #:got (alist-ref after 'b #f)
            #:name "Setting a key replaces it")
          (assert-equal #:expect 1 #:got (alist-ref after 'a #f)
            #:name "Setting a key keeps the rest")
          (assert-equal #:expect 2 #:got (alist-ref before 'b #f)
            #:name "And the alist it was given is not changed"))))

    (test "An Object Is A List Of Pairs"
      (assert-true (json-object? '((a . 1)))
        #:name "A list of pairs is an object")
      (assert-true (not (json-object? #(1 2)))
        #:name "A vector is an array, not an object"))

    (test "An Absolute Link Is Its Own"
      (assert-equal #:expect "https://other.invalid/x"
        #:got (resolve-url "https://example.invalid/a/b"
                           "https://other.invalid/x")
        #:name "A link with a scheme is not joined"))

    (test "A Scheme-Less Authority Borrows The Scheme"
      (assert-equal #:expect "https://other.invalid/x"
        #:got (resolve-url "https://example.invalid/a" "//other.invalid/x")
        #:name "A link starting with // takes the page's scheme"))

    (test "An Absolute Path Keeps The Authority"
      (assert-equal #:expect "https://example.invalid/z"
        #:got (resolve-url "https://example.invalid/a/b" "/z")
        #:name "A link starting with / is joined to the host")
      (assert-equal #:expect "file:///tmp/second.html"
        #:got (resolve-url "file:///tmp/page.html" "/tmp/second.html")
        #:name "A file page's absolute link keeps its empty authority"))

    (test "A Relative Path Is Joined To The Page's Directory"
      (assert-equal #:expect "https://example.invalid/a/c"
        #:got (resolve-url "https://example.invalid/a/b" "c")
        #:name "A relative link replaces the last segment")
      (assert-equal #:expect "file:///home/person/two.html"
        #:got (resolve-url "file:///home/person/one.html" "two.html")
        #:name "A file page is joined to its own directory"))

    (test "A Query Keeps The Page It Is Asked Of"
      (assert-equal #:expect "https://example.invalid/a/b?q=1"
        #:got (resolve-url "https://example.invalid/a/b?old=2" "?q=1")
        #:name "A link starting with ? replaces the query"))

    (test "A Fragment Keeps The Page It Points Into"
      (assert-equal #:expect "https://example.invalid/a/b?old=2#top"
        #:got (resolve-url "https://example.invalid/a/b?old=2" "#top")
        #:name "A fragment-only link keeps the page and its query")
      (assert-equal #:expect "top"
        #:got (url-fragment "https://example.invalid/page#top")
        #:name "A fragment is kept apart from the page")
      (assert-true (not (url-fragment "https://example.invalid/page"))
        #:name "A page with no fragment has none")
      (assert-equal #:expect "https://example.invalid/page"
        #:got (url-without-fragment "https://example.invalid/page#top")
        #:name "And a fragment is removed with its page"))

    (test "An Empty Link Is The Page Itself"
      (assert-equal #:expect "https://example.invalid/a"
        #:got (resolve-url "https://example.invalid/a#top" "")
        #:name "An empty link keeps the page and drops the fragment"))

    (test "A URL Is Read Apart"
      (assert-equal #:expect "https"
        #:got (url-scheme "HTTPS://example.invalid/page")
        #:name "A scheme is read in lower case")
      (assert-true (not (url-scheme "/tmp/page.html"))
        #:name "A path is not a scheme")
      (assert-equal #:expect "example.invalid:8080"
        #:got (url-host "http://example.invalid:8080/page")
        #:name "A host is the authority, with its port")
      (assert-equal #:expect "/page?q=1#top"
        #:got (url-path "http://example.invalid/page?q=1#top")
        #:name "A path is what follows the authority"))

    (test "A Condition Is Reported As One Line"
      (assert-equal #:expect "no-such-file: /tmp/missing"
        #:got (describe-condition 'no-such-file (list "/tmp/missing"))
        #:name "A key with a message is one line")
      (assert-equal #:expect "keyboard-quit"
        #:got (describe-condition 'keyboard-quit '())
        #:name "A bare key is the whole message"))

    (test "An Error Is The Message It Was Raised With"
      (assert-equal #:expect "no page named example"
        #:got (describe-error 'misc-error (list "~A" "no page named example"))
        #:name "An error raised with a format string says what it formatted")
      (assert-equal #:expect "deliberately broken"
        #:got (describe-error 'misc-error (list #f "deliberately broken"))
        #:name "And one raised by the evaluator says its own message")
      (assert-equal #:expect "no page named x"
        #:got (describe-error 'misc-error
                              (list #f "no page named ~a" (list "x")))
        #:name "With the irritants it was raised with")
      (assert-equal #:expect "keyboard-quit"
        #:got (describe-error 'keyboard-quit '())
        #:name "A condition with nothing to say says its name"))))

(define (spec)
  (veritas-run util-test-suite))
