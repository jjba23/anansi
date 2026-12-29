;; anansi -- element hints and headings, spec for `(anansi hint)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The engine-neutral half of ADR-094: the label alphabet a page's elements are
;; named with, the records the parsed answers become, the scripts that collect and
;; act on a page's elements, and the refusals a page that answered something else
;; gets.  No engine, no display and no JSON document on disk: the parsers read
;; the text a page would answer and the scripts are strings a test can read.

(define-module (veritas unit hint)
  #:use-module (veritas veritas)
  #:use-module (anansi hint)
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; The sentence of the `hint-error' THUNK raised, or #f when it raised none.
(define (refusal-message thunk)
  (catch 'hint-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

(define hint-suite
  (suite "the hint alphabet, records and page scripts of (anansi hint)"
    (test "the label alphabet is the single letters and then the pairs"
      (assert-equal #:expect "a" #:got (hint-label 0)
        #:name "the first label is a")
      (assert-equal #:expect "z" #:got (hint-label 25)
        #:name "the 26th is z")
      (assert-equal #:expect "aa" #:got (hint-label 26)
        #:name "the 27th starts the pairs")
      (assert-equal #:expect "ab" #:got (hint-label 27)
        #:name "the second pair is ab")
      (assert-equal #:expect "zz" #:got (hint-label 701)
        #:name "the last label is zz")
      (assert-equal #:expect 702
        #:got (hint-label-count)
        #:name "and the alphabet spells 702 labels")
      (assert-matches #:pattern (make-regexp "0 through 701")
        #:got (refusal-message (lambda () (hint-label 702)))
        #:name "an index past the alphabet is refused by name")
      (assert-matches #:pattern (make-regexp "not -1")
        #:got (refusal-message (lambda () (hint-label -1)))
        #:name "and so is a negative index"))

    (test "a hint record carries a label, a kind, a text and an address"
      (let ((link (make-hint "a" 'link "GNU Guile" #:url "https://gnu.org/"))
            (field (make-hint "b" 'field "Search")))
        (assert-equal #:expect "a" #:got (hint-label-of link)
          #:name "the label reads back")
        (assert-equal #:expect 'link #:got (hint-kind link)
          #:name "the kind reads back")
        (assert-equal #:expect "GNU Guile" #:got (hint-text link)
          #:name "the text reads back")
        (assert-equal #:expect "https://gnu.org/" #:got (hint-url link)
          #:name "the address reads back")
        (assert-equal #:expect #t #:got (hint-link? link)
          #:name "a link with an address is a link to open in a tab")
        (assert-equal #:expect #f #:got (hint-url field)
          #:name "a field has no address")
        (assert-equal #:expect #f #:got (hint-link? field)
          #:name "and is not a link to open in a tab")
        (assert-matches #:pattern (make-regexp "kind is link, button or field")
          #:got (refusal-message (lambda () (make-hint "c" 'image "x")))
          #:name "an unknown kind is refused")
        (assert-matches #:pattern (make-regexp "label is a non-empty string")
          #:got (refusal-message (lambda () (make-hint "" 'link "x")))
          #:name "an empty label is refused")))

    (test "the collect script paints labels and answers the elements it found"
      (let ((script (hint-collect-script)))
        (assert-true (and (string-contains script "data-anansi-hint") #t)
          #:name "the script marks its own boxes so a second run removes them")
        (assert-true (and (string-contains script "a[href]") #t)
          #:name "it finds the links")
        (assert-true (and (string-contains script "JSON.stringify") #t)
          #:name "and answers JSON")
        (assert-true (and (string-contains script "getBoundingClientRect") #t)
          #:name "an element has to have a box to be hinted")
        (assert-true (and (string-contains script "pointer-events:none") #t)
          #:name "the labels are never a pointer target")
        (assert-true (and (string-contains script "anansi-hint-label") #t)
          #:name "the boxes carry the hint-label face's class")
        (assert-true (and (string-contains script "data-anansi-hint-style") #t)
          #:name "and the sheet the face renders travels in a marked style element")
        (assert-true (and (string-contains script "};clear();const roots=documents();") #t)
          #:name "the collect script clears the previous boxes before painting new ones")
        (assert-true (and (string-contains script "contentDocument") #t)
          #:name "the script walks the page's visible same-origin frames")
        (assert-true (and (string-contains script "iframe") #t)
          #:name "and names the cross-origin frames it could not read"))
      (let ((custom (hint-collect-script
                     #:css ".anansi-hint-label { background-color: #000000; }"
                     #:include '("[data-hint]")
                     #:exclude '(".login input"))))
        (assert-true (and (string-contains custom
                                           ".anansi-hint-label { background-color: #000000; }")
                       #t)
          #:name "the face's stylesheet is embedded as the page's label sheet")
        (assert-true (and (string-contains custom "[data-hint]") #t)
          #:name "a mode's include selector joins the hintable set")
        (assert-true (and (string-contains custom "\".login input\"") #t)
          #:name "a mode's exclude selector reaches the script's exclude list"))
      (let ((named (hint-collect-script #:class "hint-box")))
        (assert-true (and (string-contains named "const CLASS=\"hint-box\";") #t)
          #:name "a face's class is the class the boxes wear"))
      (assert-matches #:pattern (make-regexp "stylesheet is a string")
        #:got (refusal-message (lambda () (hint-collect-script #:css 42)))
        #:name "a stylesheet that is not a string is refused")
      (assert-matches #:pattern (make-regexp "list of non-empty CSS selectors")
        #:got (refusal-message (lambda () (hint-collect-script #:exclude '(""))))
        #:name "an empty exclude selector is refused by name")
      (assert-matches #:pattern (make-regexp "label class is a non-empty string")
        #:got (refusal-message (lambda () (hint-collect-script #:class "  ")))
        #:name "a blank label class is refused by name"))

    (test "the follow and clear scripts name one label and answer a word"
      (let ((follow (hint-follow-script "ab")))
        (assert-true (and (string-contains follow "\"ab\"") #t)
          #:name "the follow script carries the label as a JSON string")
        (assert-true (and (string-contains follow "'stale'") #t)
          #:name "an element that is gone answers stale")
        (assert-true (and (string-contains follow "click()") #t)
          #:name "and a present element is clicked")
        (assert-matches #:pattern (make-regexp "non-empty string")
          #:got (refusal-message (lambda () (hint-follow-script "")))
          #:name "an empty label is refused")
        (let ((clear (hint-clear-script)))
          (assert-true (and (string-contains clear "'cleared'") #t)
            #:name "the clear script answers cleared")
          (assert-true (and (string-contains clear "contentDocument") #t)
            #:name "and clears labels out of the same-origin frames too"))))

    (test "the JSON a page answers becomes hint records"
      (assert-equal #:expect '()
        #:got (parse-hints "[]")
        #:name "an empty page has no hints")
      (let ((hints (parse-hints
                    (string-append
                     "[{\"label\":\"a\",\"kind\":\"link\",\"text\":\"GNU Guile\","
                     "\"url\":\"https://gnu.org/\"},"
                     "{\"label\":\"b\",\"kind\":\"field\",\"text\":\"Search\","
                     "\"url\":null},"
                     "{\"label\":\"c\",\"kind\":\"button\",\"text\":null,"
                     "\"url\":null}]"))))
        (assert-equal #:expect 3 #:got (length hints)
          #:name "three elements become three hints")
        (assert-equal #:expect '(("a" link "GNU Guile" "https://gnu.org/")
                                 ("b" field "Search" #f)
                                 ("c" button "" #f))
          #:got (map (lambda (hint)
                       (list (hint-label-of hint)
                             (hint-kind hint)
                             (hint-text hint)
                             (hint-url hint)))
                     hints)
          #:name "each one keeps its label, kind, words and address")
        (assert-equal #:expect '(#t #f #f)
          #:got (map hint-link? hints)
          #:name "only the link is a link"))
      (assert-matches #:pattern (make-regexp "not a JSON array")
        #:got (refusal-message (lambda () (parse-hints "{\"label\":\"a\"}")))
        #:name "an object is not a collection")
      (assert-matches #:pattern (make-regexp "not a JSON array")
        #:got (refusal-message (lambda () (parse-hints "not json")))
        #:name "and neither is a sentence")
      (assert-matches #:pattern (make-regexp "hint a is a \"image\"")
        #:got (refusal-message
               (lambda ()
                 (parse-hints
                  "[{\"label\":\"a\",\"kind\":\"image\",\"text\":\"x\",\"url\":null}]")))
        #:name "a kind the core has no word for is refused by label and value")
      (assert-matches #:pattern (make-regexp "has no label")
        #:got (refusal-message
               (lambda ()
                 (parse-hints "[{\"kind\":\"link\",\"text\":\"x\",\"url\":null}]")))
        #:name "an entry with no label is refused")
      (assert-equal #:expect 1
        #:got (length (parse-hints
                       (string-append
                        "{\"hints\":[{\"label\":\"a\",\"kind\":\"link\","
                        "\"text\":\"GNU Guile\",\"url\":\"https://gnu.org/\"}],"
                        "\"frames\":[\"https://ads.example/\"]}")))
        #:name "an object answer carries the same hints as the bare array"))

    (test "the frames a hint collection could not read are parsed and named"
      (assert-equal #:expect '()
        #:got (parse-hint-frames "[]")
        #:name "a page with no frame report has no skipped frame")
      (assert-equal #:expect '("https://ads.example/" "paywall")
        #:got (parse-hint-frames
               "{\"hints\":[],\"frames\":[\"https://ads.example/\",\"paywall\"]}")
        #:name "the frames array comes back as the names the page gave")
      (assert-equal #:expect '()
        #:got (parse-hint-frames "{\"hints\":[],\"frames\":null}")
        #:name "a null frames field is no skipped frame")
      (assert-matches #:pattern (make-regexp "frames are not a JSON array")
        #:got (refusal-message
               (lambda () (parse-hint-frames "{\"hints\":[],\"frames\":\"x\"}")))
        #:name "a frames field that is not an array is refused")
      (assert-matches #:pattern (make-regexp "frame name is a non-empty string")
        #:got (refusal-message
               (lambda () (parse-hint-frames "{\"hints\":[],\"frames\":[\"\"]}")))
        #:name "an empty frame name is refused"))

    (test "the heading scripts collect, scroll and parse the page's outline"
      (let ((collect (heading-collect-script)))
        (assert-true (and (string-contains collect "h1,h2,h3,h4,h5,h6") #t)
          #:name "the collect script reads the six heading levels")
        (assert-true (and (string-contains collect "aria-level") #t)
          #:name "and the ARIA heading role's own level"))
      (let ((scroll (heading-scroll-script 2)))
        (assert-true (and (string-contains scroll "store[2]") #t)
          #:name "the scroll script names the heading by its index")
        (assert-true (and (string-contains scroll "scrollIntoView") #t)
          #:name "and scrolls it into view")
        (assert-matches #:pattern (make-regexp "whole number")
          #:got (refusal-message (lambda () (heading-scroll-script -1)))
          #:name "a negative index is refused"))
      (let ((headings (parse-headings
                       "[{\"level\":1,\"text\":\"anansi\"},{\"level\":3,\"text\":\"Tabs\"}]")))
        (assert-equal #:expect '((1 "anansi") (3 "Tabs"))
          #:got (map (lambda (heading)
                       (list (heading-level heading) (heading-text heading)))
                     headings)
          #:name "the headings keep their level and words"))
      (assert-equal #:expect '()
        #:got (parse-headings "[]")
        #:name "a page with no heading is an empty outline")
      (assert-matches #:pattern (make-regexp "level is a whole number from 1 through 6")
        #:got (refusal-message
               (lambda () (parse-headings "[{\"level\":9,\"text\":\"x\"}]")))
        #:name "a level outside 1 through 6 is refused")
      (assert-matches #:pattern (make-regexp "level is a whole number from 1 through 6")
        #:got (refusal-message (lambda () (make-heading 0 "x")))
        #:name "a heading record refuses the same levels"))))

(define (spec)
  (veritas-run hint-suite))
