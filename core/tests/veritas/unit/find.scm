;; navigisto -- the page search as a value, spec for `(navigisto find)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The properties M2-04's value layer is done when it proves (README.org,
;; Section 3.6).  The commands, the prompt and the messages are the session's and
;; are proved in `veritas unit session'; what is proved here is the value they all
;; pass around: a search refuses to be built malformed, every derivation keeps the
;; query and the option it is not changing and resets the count it cannot vouch
;; for, a report is applied only to the search it names, and the sentence the echo
;; area shows is exactly one of four.
;;
;; The four sentences are asserted character for character, because they are what
;; a person reads: `3 of 17 matches for "x"' printing as `3 matches of 17' would
;; pass a test that only looked for the number, and the echo area has no room for a
;; second opinion about its wording.
;;
;; Nothing here needs a socket, a session, a thread or a display: a find is a
;; value and these properties are about values.

(define-module (veritas unit find)
  #:use-module (veritas veritas)
  #:use-module (navigisto find)
  #:export (spec))

;; The sentence of the `find-error' THUNK raised, or #f when it raised none.
(define (refusal-message thunk)
  (catch 'find-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; A search of QUERY that found MATCHES matches and is on ACTIVE of them, with the
;; two options off: the shape most properties below start from.
(define* (reported query matches active #:key (match-case #f) (regex #f))
  (make-find-state #:query query
                   #:match-case match-case
                   #:regex regex
                   #:matches matches
                   #:active active))

(define find-suite
  (suite "a page search is a query, two options and the engine's count"
    (test "a search is built from the five things it is, or refused by name"
      (let ((state (reported "navigisto" 17 3)))
        (assert-true (find-state? state)
          #:name "make-find-state answers a page search")
        (assert-equal #:expect "navigisto"
          #:got (find-query state)
          #:name "the query is what was searched for")
        (assert-equal #:expect 17
          #:got (find-matches state)
          #:name "the match count is the engine's")
        (assert-equal #:expect 3
          #:got (find-active state)
          #:name "and the active ordinal is the one the engine moved to"))
      (let ((fresh (make-find-state)))
        (assert-equal #:expect ""
          #:got (find-query fresh)
          #:name "a search made with no arguments has the empty query")
        (assert-false (find-match-case? fresh)
          #:name "no case sensitivity, which is what a find bar does")
        (assert-false (find-regex? fresh)
          #:name "and literal text, not an expression")
        (assert-equal #:expect 0 #:got (find-matches fresh)
          #:name "with no count yet")
        (assert-equal #:expect 0 #:got (find-active fresh)
          #:name "and no active match")
        (assert-false (find-open? fresh)
          #:name "the empty query is not an open search"))
      (assert-false (find-state? "navigisto")
        #:name "a string is not a page search")
      (assert-matches #:pattern (make-regexp "a find's query is a string, not 5")
        #:got (refusal-message (lambda () (make-find-state #:query 5)))
        #:name "a query that is not a string is refused, and the sentence names it")
      (assert-matches #:pattern (make-regexp "match-case is #t or #f, not \"yes\"")
        #:got (refusal-message (lambda () (make-find-state #:match-case "yes")))
        #:name "an option that is not a boolean is refused, naming the option")
      (assert-matches #:pattern (make-regexp "regex is #t or #f, not 1")
        #:got (refusal-message (lambda () (make-find-state #:regex 1)))
        #:name "and so is the other one")
      (assert-matches #:pattern (make-regexp "matches is a whole number .* not -1")
        #:got (refusal-message (lambda () (reported "x" -1 0)))
        #:name "a negative match count is refused: a count is not")
      (assert-matches #:pattern (make-regexp "active is a whole number .* not 2\\.5")
        #:got (refusal-message (lambda () (reported "x" 2 2.5)))
        #:name "a fractional active ordinal is refused, naming the field"))

    (test "a new query keeps the options and clears the count"
      (let* ((before (reported "nav" 17 3 #:match-case #t #:regex #t))
             (after (find-with-query before "navigisto")))
        (assert-equal #:expect "navigisto"
          #:got (find-query after)
          #:name "the query is the new one")
        (assert-true (find-match-case? after)
          #:name "case sensitivity is the search's, so it survives a new query")
        (assert-true (find-regex? after)
          #:name "and so is the regex option")
        (assert-equal #:expect 0
          #:got (find-matches after)
          #:name "the count is cleared: a new search has been counted by nobody")
        (assert-equal #:expect 0
          #:got (find-active after)
          #:name "and so is the active ordinal")
        (assert-true (find-open? after)
          #:name "a query that is not empty is an open search")
        (assert-true (find-open? before)
          #:name "and the old state is untouched, because a state is a value"))
      (let ((stopped (find-with-query (reported "nav" 17 3) "")))
        (assert-false (find-open? stopped)
          #:name "the empty query closes the search rather than searching for nothing")
        (assert-equal #:expect 0 #:got (find-matches stopped)
          #:name "and its count is cleared with it"))
      (assert-matches #:pattern (make-regexp "a find's query is a string, not #f")
        #:got (refusal-message
               (lambda () (find-with-query (reported "nav" 1 0) #f)))
        #:name "a new query that is not a string is refused by name")
      (assert-matches #:pattern (make-regexp "a find state is what make-find-state")
        #:got (refusal-message (lambda () (find-with-query '("nav") "x")))
        #:name "and a value that is not a search is refused before it is read"))

    (test "flipping an option keeps the query and clears the count"
      (let* ((before (reported "nav" 17 3))
             (case-sensitive (find-with-match-case before #t)))
        (assert-equal #:expect "nav"
          #:got (find-query case-sensitive)
          #:name "the query is the same text")
        (assert-true (find-match-case? case-sensitive)
          #:name "the option is the new value")
        (assert-false (find-regex? case-sensitive)
          #:name "the other option is untouched")
        (assert-equal #:expect 0
          #:got (find-matches case-sensitive)
          #:name "the count is cleared: it described the case-insensitive search")
        (assert-equal #:expect 0
          #:got (find-active case-sensitive)
          #:name "and so is the active ordinal")
        (assert-true (find-open? case-sensitive)
          #:name "the search is still open, so next and previous still work"))
      (let* ((before (reported "n.v" 4 1 #:match-case #t))
             (as-regex (find-with-regex before #t)))
        (assert-equal #:expect "n.v"
          #:got (find-query as-regex)
          #:name "the regex toggle keeps the query too")
        (assert-true (find-regex? as-regex)
          #:name "and sets the option")
        (assert-true (find-match-case? as-regex)
          #:name "leaving case sensitivity as it was")
        (assert-equal #:expect 0
          #:got (find-matches as-regex)
          #:name "and the count of the literal reading is gone"))
      (assert-matches #:pattern (make-regexp "match-case is #t or #f, not ok")
        #:got (refusal-message
               (lambda () (find-with-match-case (reported "nav" 1 0) 'ok)))
        #:name "a value that is not a boolean is refused, naming the option")
      (assert-matches #:pattern (make-regexp "regex is #t or #f, not \"yes\"")
        #:got (refusal-message
               (lambda () (find-with-regex (reported "nav" 1 0) "yes")))
        #:name "and the regex toggle refuses one too"))

    (test "a report is applied to its own query and dropped for any other"
      (let* ((before (reported "nav" 0 0))
             (applied (find-apply-report before "nav" 17 3)))
        (assert-equal #:expect 17
          #:got (find-matches applied)
          #:name "the report's count is the state's")
        (assert-equal #:expect 3
          #:got (find-active applied)
          #:name "and its active ordinal too")
        (assert-equal #:expect "nav"
          #:got (find-query applied)
          #:name "the query is the one that was searched")
        (assert-equal #:expect 0
          #:got (find-matches before)
          #:name "the state the report was applied to is untouched"))
      (let ((state (reported "navigisto" 17 3)))
        (assert-false (find-apply-report state "navi" 4 1)
          #:name "a report for text the person typed past is dropped")
        (assert-equal #:expect 17
          #:got (find-matches (or (find-apply-report state "navi" 4 1) state))
          #:name "so the count on screen is still the last one for this query")
        (assert-equal #:expect 0
          #:got (find-active (find-apply-report state "navigisto" 1 0))
          #:name "the active ordinal is the report's even when it is 0"))
      (assert-matches #:pattern (make-regexp "matches is a whole number .* not \"17\"")
        #:got (refusal-message
               (lambda () (find-apply-report (reported "nav" 0 0) "nav" "17" 0)))
        #:name "a malformed report is refused by name rather than guessed at")
      (assert-matches #:pattern (make-regexp "query is a string, not #f")
        #:got (refusal-message
               (lambda () (find-apply-report (reported "nav" 0 0) #f 0 0)))
        #:name "a report with no query is refused, because no search could match it")
      (assert-matches #:pattern (make-regexp "active is a whole number .* not -2")
        #:got (refusal-message
               (lambda () (find-apply-report (reported "nav" 0 0) "nav" 1 -2)))
        #:name "and a negative ordinal is not an ordinal"))

    (test "the summary is exactly one of four sentences, with the options appended"
      (assert-equal #:expect "3 of 17 matches for \"x\""
        #:got (find-summary (reported "x" 17 3))
        #:name "an active match reads as an ordinal of the total")
      (assert-equal #:expect "17 matches for \"x\""
        #:got (find-summary (reported "x" 17 0))
        #:name "no active match reads as a count")
      (assert-equal #:expect "no match for \"x\""
        #:got (find-summary (reported "x" 0 0))
        #:name "a search that found nothing says so")
      (assert-equal #:expect "find: cancelled"
        #:got (find-summary (make-find-state))
        #:name "the empty query is a cancelled search, not a search for nothing")
      (assert-equal #:expect "1 of 1 matches for \"a b\""
        #:got (find-summary (reported "a b" 1 1))
        #:name "the query is shown as it was typed, spaces and all")
      (assert-equal #:expect "2 of 5 matches for \"n.v\" (case-sensitive)"
        #:got (find-summary (reported "n.v" 5 2 #:match-case #t))
        #:name "a case-sensitive count says so")
      (assert-equal #:expect "2 of 5 matches for \"n.v\" (regular expression)"
        #:got (find-summary (reported "n.v" 5 2 #:regex #t))
        #:name "a regex count says so, and says which option it was")
      (assert-equal #:expect
        "2 of 5 matches for \"n.v\" (case-sensitive) (regular expression)"
        #:got (find-summary (reported "n.v" 5 2 #:match-case #t #:regex #t))
        #:name "both options are named in one fixed order")
      (assert-equal #:expect "no match for \"q\" (case-sensitive)"
        #:got (find-summary (reported "q" 0 0 #:match-case #t))
        #:name "the found-nothing sentence carries the options too")
      (assert-equal #:expect "find: cancelled"
        #:got (find-summary (reported "" 0 0 #:match-case #t #:regex #t))
        #:name
        (string-append "a cancelled search names no options: no search ran, so "
                       "there is nothing their words could describe"))
      (assert-matches #:pattern (make-regexp "a find state is what make-find-state")
        #:got (refusal-message (lambda () (find-summary #f)))
        #:name "a value that is not a search is refused before a sentence is made"))))

(define (spec)
  (veritas-run find-suite))
