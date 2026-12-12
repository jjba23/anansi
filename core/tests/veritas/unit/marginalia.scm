;; anansi -- the annotation vocabulary, spec for `(anansi marginalia)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The formatting properties a prompt row's margin relies on: empty facts are
;; left out, a width is respected, a byte count is short, and a site is read
;; from an address without the shell of its scheme and path.

(define-module (veritas unit marginalia)
  #:use-module (veritas veritas)
  #:use-module (anansi marginalia)
  #:export (spec))

;; The sentence of the `marginalia-error' THUNK raised, or #f when it raised none.
(define (refusal-message thunk)
  (catch 'marginalia-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

(define marginalia-suite
  (suite "annotations are short, complete facts"
    (test "empty parts are left out of an annotation"
      (assert-equal #:expect "buffer · chromium"
        #:got (marginalia-join (list "buffer" #f "" "chromium"))
        #:name "a missing fact leaves no empty slot")
      (assert-equal #:expect ""
        #:got (marginalia-join '())
        #:name "no facts is an empty annotation")
      (assert-equal #:expect "C-x C-f, F5"
        #:got (marginalia-keys '("C-x C-f" "" #f "F5"))
        #:name "keys are joined with commas and empty ones are left out"))

    (test "a long annotation is cut to its width with an ellipsis"
      (assert-equal #:expect "abcdef"
        #:got (marginalia-truncate "abcdef" 6)
        #:name "text that fits is unchanged")
      (assert-equal #:expect "abcde…"
        #:got (marginalia-truncate "abcdefgh" 6)
        #:name "a cut string is the width that was asked for")
      (assert-equal #:expect "…"
        #:got (marginalia-truncate "anything" 1)
        #:name "a width of one is the ellipsis alone")
      (assert-matches #:pattern (make-regexp "positive")
        #:got (refusal-message (lambda () (marginalia-truncate "x" 0)))
        #:name "a width must be positive"))

    (test "bytes are short and stay in the unit that fits"
      (assert-equal #:expect "0 B" #:got (marginalia-bytes 0)
        #:name "zero bytes is a byte count")
      (assert-equal #:expect "512 B" #:got (marginalia-bytes 512)
        #:name "a small file stays in bytes")
      (assert-equal #:expect "1.0 KiB" #:got (marginalia-bytes 1024)
        #:name "a kibibyte is written in KiB")
      (assert-equal #:expect "1.5 KiB" #:got (marginalia-bytes 1536)
        #:name "a half kibibyte has one decimal")
      (assert-equal #:expect "1.0 MiB" #:got (marginalia-bytes 1048576)
        #:name "a mebibyte is written in MiB")
      (assert-matches #:pattern (make-regexp "whole number")
        #:got (refusal-message (lambda () (marginalia-bytes -1)))
        #:name "a negative byte count is refused"))

    (test "a count says its word in the right number"
      (assert-equal #:expect "1 visit" #:got (marginalia-count 1 "visit" "visits")
        #:name "one takes the singular")
      (assert-equal #:expect "3 visits" #:got (marginalia-count 3 "visit" "visits")
        #:name "more than one takes the plural")
      (assert-equal #:expect "0 visits" #:got (marginalia-count 0 "visit" "visits")
        #:name "zero takes the plural"))

    (test "a site is read from an address without its scheme or path"
      (assert-equal #:expect "example.org"
        #:got (marginalia-domain "https://example.org/path?q=1#top")
        #:name "the scheme, path, query and fragment are left out")
      (assert-equal #:expect "example.org"
        #:got (marginalia-domain "https://www.example.org/")
        #:name "www is left out")
      (assert-equal #:expect "example.org"
        #:got (marginalia-domain "example.org:8080/x")
        #:name "a port is left out")
      (assert-equal #:expect "mailto"
        #:got (marginalia-domain "mailto:someone@example.org")
        #:name "a mail address names its scheme")
      (assert-equal #:expect ""
        #:got (marginalia-domain "")
        #:name "an empty address has no site"))))

(define (spec)
  (veritas-run marginalia-suite))
