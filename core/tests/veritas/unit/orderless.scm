;; anansi -- orderless completion, spec for `(anansi orderless)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The properties the completion style is done when it proves: words match in
;; any order, every word must match, a title match beats a detail match, and the
;; syntax (anchors, exact, flex, initialism, negation and escaping) asks for the
;; match it documents.  The fields here are the prompt's weights, so a score
;; compared in this file is a score the browser will compare.

(define-module (veritas unit orderless)
  #:use-module (veritas veritas)
  #:use-module (anansi orderless)
  #:export (spec))

;; The prompt's fields for one row: a title, a detail and an annotation.
(define* (fields title #:key (detail "") (annotation ""))
  (list (cons 300 title) (cons 200 detail) (cons 100 annotation)))

;; The score of QUERY against one row.
(define* (score query title #:key (detail "") (annotation ""))
  (orderless-score (orderless-parse query) (fields title #:detail detail
                                                   #:annotation annotation)))

;; The kinds of the terms a query parses into, for the syntax properties.
(define (term-kinds query)
  (map orderless-term-kind (orderless-parse query)))

;; Whether QUERY matches a row, as a boolean for `assert-true'.  A score is a
;; number -- zero is a match -- and an assertion that wants #t must not mistake
;; a match's number for a failure.
(define* (matches? query title #:key (detail "") (annotation ""))
  (and (score query title #:detail detail #:annotation annotation) #t))

(define orderless-suite
  (suite "orderless matches words in any order and ranks what a person meant"
    (test "an empty query is not a filter, and a missing word excludes the row"
      (assert-equal #:expect 0
        #:got (score "" "anything")
        #:name "an empty query matches with a zero score")
      (assert-equal #:expect 0
        #:got (score "   " "anything")
        #:name "a whitespace-only query is empty too")
      (assert-equal #:expect #f
        #:got (score "anything missing" "anything")
        #:name "every positive term must match")
      (assert-equal #:expect #t
        #:got (orderless-match? (orderless-parse "") (fields "anything"))
        #:name "an empty term list matches every row"))

    (test "words match in any order and in either case"
      (assert-true (matches? "code browser" "Browser Codeberg")
        #:name "words match when they appear in the other order")
      (assert-true (matches? "BROWSER CODE" "codeberg browser")
        #:name "case is ignored in the query and the fields")
      (assert-equal #:expect #f
        #:got (score "code missing" "Browser Codeberg")
        #:name "one word that does not match rejects the row"))

    (test "a title match outranks a detail match and a detail match outranks an annotation"
      (let ((title (score "codeberg" "Codeberg" #:detail "somewhere else"))
            (detail (score "codeberg" "Somewhere else" #:detail "Codeberg"))
            (annotation (score "codeberg" "Somewhere else" #:detail "a place"
                               #:annotation "Codeberg")))
        (assert-true (> title detail)
          #:name "the same word in the title scores above the detail")
        (assert-true (> detail annotation)
          #:name "the same word in the detail scores above the annotation")
        (assert-true (> annotation 0)
          #:name "an annotation is searchable")
        ;; The field gap is wider than a match-quality bonus, so the field order
        ;; is strict even when the weaker field matches better.
        (assert-true (> (score "code" "xxcodexx" #:detail "nothing")
                        (score "code" "nothing" #:detail "code"))
          #:name "a title substring beats a detail exact match")
        (assert-true (> (score "code" "nothing" #:detail "xxcodexx")
                        (score "code" "nothing" #:detail "nothing else"
                               #:annotation "code"))
          #:name "a detail substring beats an annotation exact match")))

    (test "an early match and a word start score better than a late or middle one"
      (let ((start (score "code" "Codeberg"))
            (middle (score "berg" "Codeberg"))
            (late (score "code" "A much longer title about code")))
        (assert-true (> start middle)
          #:name "a match at the start of a word beats one in its middle")
        (assert-true (> start late)
          #:name "an early match beats a late one")))

    (test "the syntax asks for the match it names"
      (assert-equal #:expect '(prefix suffix exact flex initialism)
        #:got (term-kinds "^code code$ =code ~cdbr 'cb")
        #:name "each prefix is parsed as its own kind")
      (assert-true (matches? "^code" "Codeberg")
        #:name "^ anchors to the start of a field")
      (assert-equal #:expect #f
        #:got (score "^code" "Encode")
        #:name "a prefix does not match in the middle")
      (assert-true (matches? "berg$" "Codeberg")
        #:name "$ anchors to the end of a field")
      (assert-equal #:expect #f
        #:got (score "code$" "Codeberg")
        #:name "a suffix does not match a prefix")
      (assert-true (matches? "=codeberg" "Codeberg")
        #:name "= asks for the whole field")
      (assert-equal #:expect #f
        #:got (score "=code" "Codeberg")
        #:name "= rejects a mere prefix")
      (assert-true (matches? "^codeberg$" "Codeberg")
        #:name "both anchors are an exact field match")
      (assert-true (matches? "~cdbr" "Codeberg")
        #:name "~ matches a flexible subsequence")
      (assert-equal #:expect #f
        #:got (score "~rbcd" "Codeberg")
        #:name "flex keeps the order of the characters")
      (assert-true (matches? "'cb" "Code Browser")
        #:name "an initialism matches the first letters of words")
      (assert-equal #:expect #f
        #:got (score "'bc" "Code Browser")
        #:name "an initialism is taken in the field's order"))

    (test "a negated term excludes and can be escaped"
      (assert-equal #:expect #f
        #:got (score "browser !forge" "Browser" #:detail "a forge")
        #:name "! removes a row that matches the rest of the term")
      (assert-true (matches? "browser !forge" "Browser" #:detail "a docs site")
        #:name "a row without the excluded word still matches")
      (assert-true (matches? "\\!important" "This is !important")
        #:name "a backslash searches for literal punctuation")
      (assert-equal #:expect 'substring
        #:got (car (term-kinds "\\!important"))
        #:name "an escaped ! is not a negation")
      (assert-true (matches? "\\^code" "A ^code here")
        #:name "an escaped ^ is not an anchor"))))

(define (spec)
  (veritas-run orderless-suite))
