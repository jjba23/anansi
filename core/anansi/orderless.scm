;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Orderless completion: a query is a set of terms, and a candidate matches
;; when every term matches somewhere in it, in any order (the equivalent of
;; Emacs's orderless completion style, for anansi's prompt buffer).
;;
;; A term is one word of what a person typed.  Plain terms are case-insensitive
;; substrings; a leading `^' anchors a term to the start of a field, a trailing
;; `$' to its end, `=' asks for the whole field, `~' for a flexible subsequence
;; and `'' for the initials of the field's words.  A leading `!' excludes rows
;; that match the rest of the term.  A backslash makes the next character
;; literal, so `\!' searches for an exclamation mark.
;;
;; Matching is pure and synchronous, like the prompt that calls it.  Scoring
;; rewards the title over the detail and the detail over the annotation, an
;; early match over a late one, and a word start over the middle of a word.
;; Two rows with the same score keep the order their sources offered them,
;; because a stable list is easier to trust than one that moves on a tie.

(define-module (anansi orderless)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (orderless-parse
            orderless-term?
            orderless-term-kind
            orderless-term-text
            orderless-term-negated?
            orderless-match?
            orderless-score))

(define (refuse procedure message . arguments)
  (apply scm-error 'orderless-error procedure message arguments (list #f)))

;; One parsed term: what kind of match it asks for, the text to look for, and
;; whether it excludes instead of includes.  The term is a value so that a
;; prompt parses a query once and scores every row with the same terms.
(define-record-type <orderless-term>
  (%make-term kind text negated?)
  %orderless-term?
  (kind %orderless-term-kind)
  (text %orderless-term-text)
  (negated? %orderless-term-negated?))

(define (orderless-term? value)
  "Return @code{#t} when @var{value} is an orderless query term."
  (%orderless-term? value))

(define (orderless-term-kind term)
  "Return @var{term}'s kind, the query syntax it was written with."
  (%orderless-term-kind term))

(define (orderless-term-text term)
  "Return @var{term}'s text, the word or pattern to match."
  (%orderless-term-text term))

(define (orderless-term-negated? term)
  "Return @code{#t} when @var{term} must not match a row."
  (%orderless-term-negated? term))

;; A character that can be part of a word for the initialism style.  Hyphens,
;; slashes, dots and spaces all start a new word, so `m-x' has the initials `mx'
;; and `codeberg.org' has `co'.
(define (word-char? character)
  (or (char-alphabetic? character) (char-numeric? character)))

;; Remove one backslash from an escaped character anywhere in TEXT.  The first
;; character of a token is handled before this is called, because a backslash
;; there is what stops `^', `$', `=', `~', `'' and `!' from being syntax.
(define (unescape-token text)
  (let loop ((characters (string->list text)) (out '()))
    (cond
      [(null? characters) (list->string (reverse out))]
      [(and (char=? (car characters) #\\)
         (pair? (cdr characters)))
       (loop (cddr characters) (cons (cadr characters) out))]
      [else (loop (cdr characters) (cons (car characters) out))])))

;; Split TERM into the kind of match it asks for and the text it looks for.
;; Both anchors together are an exact field match; a prefix is checked before a
;; suffix, so `^foo$' is exact and `^foo' is a prefix.
(define (classify-term term)
  (let ((length (string-length term)))
    (cond
      [(and (> length 2)
         (char=? (string-ref term 0) #\^)
         (char=? (string-ref term (- length 1)) #\$))
       (cons 'exact (substring term 1 (- length 1)))]
      [(and (> length 1) (char=? (string-ref term 0) #\^))
       (cons 'prefix (substring term 1 length))]
      [(and (> length 1) (char=? (string-ref term 0) #\=))
       (cons 'exact (substring term 1 length))]
      [(and (> length 1) (char=? (string-ref term 0) #\~))
       (cons 'flex (substring term 1 length))]
      [(and (> length 1) (char=? (string-ref term 0) #\'))
       (cons 'initialism (substring term 1 length))]
      [(and (> length 1) (char=? (string-ref term (- length 1)) #\$))
       (cons 'suffix (substring term 0 (- length 1)))]
      [else (cons 'substring term)])))

;; One token as a term, or #f when the token is only syntax.  A lone `!' is
;; text rather than an empty exclusion, because a person may search for one.
(define (parse-token token)
  (let* ((length (string-length token))
         (negated? (and (> length 1) (char=? (string-ref token 0) #\!)))
         (body (if negated? (substring token 1) token))
         (body-length (string-length body)))
    (and (> body-length 0)
      (if (char=? (string-ref body 0) #\\)
        (%make-term 'substring (unescape-token (substring body 1)) negated?)
        (let* ((classified (classify-term body))
               (kind (car classified))
               (text (unescape-token (cdr classified))))
          (and (> (string-length text) 0)
            (%make-term kind text negated?)))))))

(define (orderless-parse query)
  "Return QUERY as a list of orderless terms.

Each term is one whitespace-separated word.  A plain word asks for a
case-insensitive substring; @code{^word} asks for a prefix, @code{word$} for a
suffix, @code{=word} for the whole field, @code{~word} for a flexible
subsequence and @code{'word} for the initials of the field's words.  A leading
@code{!} negates a term, and a backslash makes the next character literal.  An
empty or whitespace-only query has no terms, which matches every row."
  (unless (string? query)
    (refuse 'orderless-parse "an orderless query is a string, not ~s" query))
  (filter-map parse-token (string-tokenize query)))

;; Where NEEDLE appears in HAYSTACK for the anchored kinds, or #f.  The two
;; strings are already lower-cased by the caller.
(define (match-position kind needle haystack)
  (case kind
    [(substring) (string-contains haystack needle)]
    [(prefix) (and (string-prefix? needle haystack) 0)]
    [(suffix) (and (string-suffix? needle haystack)
                (- (string-length haystack) (string-length needle)))]
    [(exact) (and (string=? needle haystack) 0)]
    [else #f]))

;; Answer whether NEEDLE, the characters of a flexible term, appear in
;; HAYSTACK in order and without gaps that matter.
(define (subsequence? needle haystack)
  (let loop ((needle (string->list needle)) (haystack (string->list haystack)))
    (cond
      [(null? needle) #t]
      [(null? haystack) #f]
      [(char=? (car needle) (car haystack)) (loop (cdr needle) (cdr haystack))]
      [else (loop needle (cdr haystack))])))

;; The first character of every word in TEXT, in order.  `M-x mode' has the
;; initials `mxm', because a hyphen separates words like a space does.
(define (initials text)
  (let loop ((characters (string->list text)) (previous-word? #f) (out '()))
    (cond
      [(null? characters) (list->string (reverse out))]
      [else
        (let ((word? (word-char? (car characters))))
          (loop (cdr characters)
                word?
                (if (and word? (not previous-word?))
                  (cons (car characters) out)
                  out)))])))

(define (term-match-text? kind needle haystack)
  (case kind
    [(substring) (and (string-contains haystack needle) #t)]
    [(prefix) (string-prefix? needle haystack)]
    [(suffix) (string-suffix? needle haystack)]
    [(exact) (string=? needle haystack)]
    [(flex) (subsequence? needle haystack)]
    [(initialism) (string-prefix? needle (initials haystack))]
    [else #f]))

;; Whether POSITION in TEXT starts a word.  The first character always does,
;; and so does a character whose predecessor is not a letter or a digit.
(define (word-start? text position)
  (or (= position 0)
    (not (word-char? (string-ref text (- position 1))))))

;; How well TERM matches FIELD, whose source weight is WEIGHT, or #f when it
;; does not.  The title, detail and annotation weights are the prompt's; this
;; module only adds the match's own quality.
(define (term-field-score term weight field)
  (let* ((kind (orderless-term-kind term))
         (needle (string-downcase (orderless-term-text term)))
         (haystack (string-downcase field)))
    (and (term-match-text? kind needle haystack)
      (let ((position (match-position kind needle haystack)))
        (+ weight
           (case kind
             [(substring) 24]
             [(prefix) 38]
             [(suffix) 18]
             [(exact) 60]
             [(flex) 8]
             [(initialism) 32]
             [else 0])
           (if position
             (+ (if (word-start? haystack position) 6 0)
                (max 0 (- 12 (min 12 position))))
             0))))))

;; The best score TERM earns across FIELDS, or #f when it matches none.  Each
;; field is a pair of a weight and the text to search.
(define (best-field-score term fields)
  (let ((scores
         (filter-map (lambda (field)
                       (and (pair? field) (string? (cdr field))
                         (term-field-score term (car field) (cdr field))))
                     fields)))
    (and (pair? scores) (apply max scores))))

;; Whether TERM matches any field, which is all a negated term needs to know.
(define (term-matches-any? term fields)
  (any (lambda (field)
         (and (pair? field) (string? (cdr field))
           (term-match-text? (orderless-term-kind term)
                             (string-downcase (orderless-term-text term))
                             (string-downcase (cdr field)))))
       fields))

(define (orderless-score terms fields)
  "Return how well TERMS match FIELDS, or @code{#f} when they do not.

Every positive term must match at least one field, and no negated term may
match any.  Each field is a pair of a weight and its text, so a caller can say
that a title match is worth more than a detail match; the prompt uses 300 for the
title, 200 for the detail and 100 for the annotation.  The score is the sum of the
best field score for each positive term, plus a small bonus for an early match
and a word start.  An empty term list scores 0, which means every row matches:
an empty query is not a filter."
  (let loop ((remaining terms) (total 0))
    (cond
      [(null? remaining) total]
      [(orderless-term-negated? (car remaining))
       (if (term-matches-any? (car remaining) fields)
         #f
         (loop (cdr remaining) total))]
      [else
        (let ((best (best-field-score (car remaining) fields)))
          (and best (loop (cdr remaining) (+ total best))))])))

(define (orderless-match? terms fields)
  "Answer whether TERMS match FIELDS, in the sense @code{orderless-score} uses."
  (not (eq? #f (orderless-score terms fields))))
