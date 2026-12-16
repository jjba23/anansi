;; anansi -- the character and emoji pickers, spec for `(anansi characters)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The data and the insertion script the two `C-x 8' pickers share.  Three
;; properties are proved here: the tables are consistent (a glyph is what its
;; code points say, and no row has a twin), a query finds rows by name, alias or
;; code point and refuses a query that is not a code point, and the page script
;; is one expression that inserts text at the caret and answers the two words
;; the session switches on.

(define-module (veritas unit characters)
  #:use-module (veritas veritas)
  #:use-module (anansi characters)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

(define (refusal-message thunk)
  (catch 'character-error
         (lambda () (thunk) #f)
         (lambda (key subroutine message arguments data)
           (apply format #f message arguments))))

(define characters-suite
  (suite "the character and emoji pickers are checked tables and one page script"
    (test "a code point has the spellings a person types"
      (assert-equal #:expect #x2014
        #:got (parse-code-point "2014")
        #:name "plain hex is a code point, as Emacs reads it")
      (assert-equal #:expect #x2014
        #:got (parse-code-point "#x2014")
        #:name "and #x is the Lisp spelling")
      (assert-equal #:expect #x2014
        #:got (parse-code-point "0x2014")
        #:name "and 0x is the C spelling")
      (assert-equal #:expect #x1F600
        #:got (parse-code-point "U+1F600")
        #:name "and U+ is the Unicode spelling")
      (assert-equal #:expect 8212
        #:got (parse-code-point "#d8212")
        #:name "a decimal code point is asked for with #d")
      (assert-equal #:expect #xE9
        #:got (parse-code-point "e9")
        #:name "a short hex token that holds a digit is a code point")
      (assert-equal #:expect #f
        #:got (parse-code-point "em dash")
        #:name "a name is not a code point")
      (assert-equal #:expect #f
        #:got (parse-code-point "face")
        #:name "an all-letter word is a name, not a code point")
      (assert-equal #:expect #f
        #:got (parse-code-point "#xD800")
        #:name "a surrogate is not a scalar value")
      (assert-equal #:expect #f
        #:got (parse-code-point "0")
        #:name "a control character below U+0020 is not offered")
      (assert-equal #:expect #f
        #:got (parse-code-point "110000")
        #:name "and a value above U+10FFFF is refused"))

    (test "a code point prints as its character and its label"
      (assert-equal #:expect "—"
        #:got (code-point->string #x2014)
        #:name "the character is the scalar value")
      (assert-equal #:expect "U+2014"
        #:got (code-point->label #x2014)
        #:name "the label is upper case and at least four digits")
      (assert-equal #:expect "U+1F600"
        #:got (code-point->label #x1F600)
        #:name "and a plane-1 code point keeps all its digits")
      (assert-matches #:pattern (make-regexp "not a printable Unicode scalar")
        #:got (refusal-message (lambda () (code-point->string #x1)))
        #:name "a control character is refused by name"))

    (test "both tables are consistent and each row has one id"
      (let ((characters (character-entries))
            (emojis (emoji-entries)))
        (assert-true (> (length characters) 200)
          #:name "the character table is more than a handful of rows")
        (assert-true (> (length emojis) 200)
          #:name "the emoji table is more than a handful of rows")
        (assert-equal #:expect (length characters)
          #:got (length (delete-duplicates
                         (map character-entry-id characters)))
          #:name "no two characters share an id")
        (assert-equal #:expect (length emojis)
          #:got (length (delete-duplicates
                         (map character-entry-id emojis)))
          #:name "no two emoji share an id")
        (assert-true (every (lambda (entry)
                              (and (= 1 (string-length
                                         (character-entry-glyph entry)))
                                (string=? (character-entry-glyph entry)
                                          (code-point->string
                                           (car (character-entry-code-points
                                                 entry))))
                                (not (string-null?
                                      (character-entry-name entry)))))
                            characters)
          #:name "every character is one scalar value and carries a name")
        (assert-true (every (lambda (entry)
                              (let ((glyph (character-entry-glyph entry)))
                                (and (not (string-null? glyph))
                                  (equal? (map char->integer
                                               (string->list glyph))
                                          (character-entry-code-points entry))
                                  (not (string-null?
                                        (character-entry-name entry))))))
                            emojis)
          #:name "every emoji's code points are read from its own glyph")))

    (test "a query finds a row by name, alias or code point"
      (let ((characters (character-entries-for-query "em dash"))
            (by-point (character-entries-for-query "2014"))
            (unknown (character-entries-for-query "U+4E2D"))
            (emoji (emoji-entries-for-query "grin")))
        (assert-equal #:expect '("—  EM DASH")
          #:got (map character-entry-title characters)
          #:name "a name finds the character")
        (assert-equal #:expect '("—  EM DASH")
          #:got (map character-entry-title by-point)
          #:name "a code point finds the same row once")
        (assert-equal #:expect '("中  U+4E2D")
          #:got (map character-entry-title unknown)
          #:name "a code point outside the table is generated by its label")
        (assert-true (and (find (lambda (entry)
                                  (equal? (character-entry-glyph entry) "😀"))
                                emoji)
                       #t)
          #:name "an emoji word finds the emoji whose name holds it")
        (assert-true (and (find (lambda (entry)
                                  (equal? (character-entry-glyph entry) "❤️"))
                                (emoji-entries-for-query "heart love"))
                       #t)
          #:name "two words in any order find a heart")
        (assert-equal #:expect (length (emoji-entries))
          #:got (length (emoji-entries-for-query ""))
          #:name "an empty query offers every emoji")))

    (test "the insert script is one expression that answers inserted or no-editable"
      (let ((script (insert-text-script "—")))
        (assert-true (and (string-prefix? "(function()" script) #t)
          #:name "the script is one JavaScript expression")
        (assert-true (and (string-contains script "setRangeText") #t)
          #:name "a field is edited through setRangeText")
        (assert-true (and (string-contains script "isContentEditable") #t)
          #:name "and a contenteditable element through a Selection range")
        (assert-true (and (string-contains script "inserted") #t)
          #:name "the script names the answer the core switches on")
        (assert-true (and (string-contains script "no-editable") #t)
          #:name "and the answer a page with no caret gives")
        (assert-true (and (string-contains script "dispatchEvent") #t)
          #:name "the page's own listeners are told about the edit"))
      (let ((script (insert-text-script "a\"b")))
        (assert-true (and (string-contains script "\"a\\\"b\"") #t)
          #:name "a quote in the text cannot end the JSON string literal")))

    (test "an entry's preview names its glyph, name, label and detail"
      (let ((entry (car (character-entries-for-query "em dash"))))
        (assert-equal #:expect "—  EM DASH"
          #:got (character-entry-title entry)
          #:name "the title leads with the glyph")
        (assert-equal #:expect "U+2014"
          #:got (character-entry-annotation entry)
          #:name "the annotation is the code-point label")
        (assert-true (and (string-contains (character-entry-detail entry) "dash") #t)
          #:name "the detail names the group and the aliases")
        (assert-true (and (string-contains (character-entry-preview entry) "EM DASH")
                       #t)
          #:name "and the preview reads on one line")))))

(define (spec)
  (veritas-run characters-suite))
