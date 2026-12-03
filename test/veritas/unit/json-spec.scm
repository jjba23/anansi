;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto json), the reader and writer every engine
;;; driver speaks: Chrome's DevTools protocol, Firefox's Marionette, and the
;;; WebDriver dialect WebKit and Ladybird answer.
;;;
;;; The cases that matter are the ones a protocol leans on: an object
;;; nested in an array, an escaped quote, a number inside a string, and
;;; null, which is not false -- a driver that read null as #f would think a
;;; protocol had answered "no" where it had answered "nothing".

;;; Code:

(define-module (veritas unit json-spec)
  #:use-module (navigisto json)
  #:use-module (veritas veritas)
  #:export (spec))

(define json-test-suite
  (suite "json test suite"
    #:shuffle? #f #:concurrent? #f
    (test "An Object Is Read Into An Alist Of Symbols"
      (assert-equal #:expect '((method . "Page.navigate") (id . 3))
        #:got (json-read "{\"method\":\"Page.navigate\",\"id\":3}")
        #:name "A protocol's request keeps its keys and its values")
      (assert-equal #:expect '((result . ((result . ((type . "string")
                                                     (value . "ok"))))))
        #:got (json-read
               "{\"result\":{\"result\":{\"type\":\"string\",\"value\":\"ok\"}}}")
        #:name "A nested answer keeps its shape"))

    (test "An Array Is Read Into A Vector"
      (assert-equal #:expect #(1 2 3) #:got (json-read "[1,2,3]")
        #:name "An array is a vector, not a list")
      (assert-equal #:expect '#(((id . 1)) ((id . 2)))
        #:got (json-read "[{\"id\":1},{\"id\":2}]")
        #:name "An array of objects is a vector of alists"))

    (test "A String Keeps Its Escapes"
      (assert-equal #:expect "a\"b" #:got (json-read "\"a\\\"b\"")
        #:name "An escaped quote is one character")
      (assert-equal #:expect "a\nb" #:got (json-read "\"a\\nb\"")
        #:name "An escaped newline is a newline")
      (assert-equal #:expect "café" #:got (json-read "\"caf\\u00e9\"")
        #:name "A \\u escape is its character"))

    (test "The Three Literals Are Three Values"
      (assert-true (eq? #t (json-read "true"))
        #:name "True is true")
      (assert-true (eq? #f (json-read "false"))
        #:name "False is false")
      (assert-true (eq? 'null (json-read "null"))
        #:name "And null is neither of them"))

    (test "Numbers Are Read As Numbers"
      (assert-equal #:expect 1.5 #:got (json-read "1.5")
        #:name "A fractional number is a number")
      (assert-equal #:expect -2 #:got (json-read "-2")
        #:name "A negative number is a number")
      (assert-equal #:expect 1024 #:got (json-read "1024")
        #:name "A whole number is a number"))

    (test "Trailing Space Is Allowed And Trailing Content Is Not"
      (assert-equal #:expect '((a . 1)) #:got (json-read " {\"a\":1} ")
        #:name "Space around the value is allowed")
      (assert-true (catch 'misc-error
                          (lambda () (json-read "{} {}") #f)
                          (lambda arguments #t))
        #:name "Two values are an error, not the first of them"))

    (test "A Value Is Written As JSON"
      (assert-equal #:expect "{\"method\":\"Page.navigate\",\"id\":3}"
        #:got (json-write '((method . "Page.navigate") (id . 3)))
        #:name "An object is written with its keys")
      (assert-equal #:expect "[1,2,3]" #:got (json-write #(1 2 3))
        #:name "A vector is written as an array")
      (assert-equal #:expect "[1,2,3]" #:got (json-write '(1 2 3))
        #:name "A list of values is written as an array")
      (assert-equal #:expect "[false,true]" #:got (json-write '(#f #t))
        #:name "False and true are written as false and true")
      (assert-equal #:expect "null" #:got (json-write 'null)
        #:name "Null is written as null"))

    (test "A String Is Written With Its Escapes"
      (assert-equal #:expect "\"a\\\"b\"" #:got (json-write "a\"b")
        #:name "A quote is escaped")
      (assert-equal #:expect "\"a\\nb\"" #:got (json-write "a\nb")
        #:name "A newline is escaped")
      (assert-equal #:expect "\"a\\tb\"" #:got (json-write "a\tb")
        #:name "A tab is escaped")
      (assert-equal #:expect "\"a\\\\b\"" #:got (json-write "a\\b")
        #:name "A backslash is escaped")
      (assert-equal #:expect "\"\\u0001\""
        #:got (json-write (string (integer->char 1)))
        #:name "A control character is escaped as a \\u escape"))

    (test "The Empty Values Are Written"
      (assert-equal #:expect "{}" #:got (json-write '())
        #:name "An empty object is an empty object")
      (assert-equal #:expect "[]" #:got (json-write #())
        #:name "An empty vector is an empty array"))

    (test "A Value Is Written And Read Back The Same"
      (for-each
       (lambda (value)
         (assert-equal #:expect value
           #:got (json-read (json-write value))
           #:name "A value survives being written and read"))
       (list '((a . 1) (b . #t) (c . "text"))
             '#(1 2.5 "three" #t #f)
             '((nested . ((list . #(1 2 3)))))
             'null
             "a string with \" and \\ and \n")))

    (test "A Value Is Reached Key By Key"
      (let ((answer (json-read "{\"id\":1,\"result\":{\"value\":\"ok\"}}")))
        (assert-equal #:expect 1 #:got (json-ref answer 'id)
          #:name "A key is found")
        (assert-equal #:expect "ok"
          #:got (json-ref (json-ref answer 'result) 'value)
          #:name "A nested key is found")
        (assert-true (not (json-ref answer 'missing))
          #:name "A missing key is false")
        (assert-equal #:expect 'absent #:got (json-ref* answer 'missing 'absent)
          #:name "And a caller can ask for something other than false"))
      (assert-equal #:expect 2 #:got (json-ref #(1 2 3) 1)
        #:name "An array is reached by index")
      (assert-true (not (json-ref #(1 2 3) 9))
        #:name "An index past the end is false"))))

(define (spec)
  (veritas-run json-test-suite))
