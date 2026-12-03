;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Every engine the browser drives is spoken to in JSON: Chrome's DevTools
;;; protocol, Firefox's Marionette, and the WebDriver dialect that WebKit and
;;; Ladybird both answer.  So the browser carries its own reader and writer
;;; rather than depending on guile-json, which is not part of Guile's core and
;;; would be one more package an installation has to get right before a page
;;; can be drawn.
;;;
;;; The shape is guile-json's, so a reader who knows one knows the other:
;;; objects are alists with symbol keys, arrays are vectors, `true' and
;;; `false' are #t and #f, and null is the symbol `null' -- which is not #f,
;;; because a protocol that answers null to "no value" and false to "no" is
;;; two different answers.
;;;
;;; The reader is strict and the writer is small on purpose: a request the
;;; browser writes is built by the browser, and a page the browser reads is
;;; JSON a protocol produced, so a reader that guessed at malformed input
;;; would be guessing on the browser's behalf.

;;; Code:

(define-module (navigisto json)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (json-read
            json-write
            json-ref
            json-ref*
            json-object?
            json-array?))

(define (json-object? value)
  "Return #t when VALUE is a JSON object read from a protocol."
  (and (list? value) (every pair? value)))

(define (json-array? value)
  "Return #t when VALUE is a JSON array read from a protocol."
  (vector? value))

;;; ---- Reading ---------------------------------------------------------------

(define (space? ch)
  (memv ch '(#\space #\tab #\newline #\return)))

(define (skip-space text index)
  "Return the index of the first character of TEXT after INDEX that is not space."
  (let loop ((index index))
    (if (and (< index (string-length text)) (space? (string-ref text index)))
      (loop (+ index 1))
      index)))

(define (json-fail message . args)
  (apply error (string-append "json: " message) args))

(define (expect text index chars)
  "Return INDEX + 1 when TEXT has one of CHARS there, and fail otherwise."
  (if (and (< index (string-length text)) (memv (string-ref text index) chars))
    (+ index 1)
    (json-fail (format #f "expected ~s at ~a" chars index))))

(define (hex-digit ch)
  "Return the value of the hexadecimal digit CH, or #f when it is not one."
  (cond ((char-numeric? ch)
         (- (char->integer ch) (char->integer #\0)))
        ((memv (char-upcase ch) '(#\A #\B #\C #\D #\E #\F))
         (+ 10 (- (char->integer (char-upcase ch)) (char->integer #\A))))
        (else #f)))

(define (parse-hex4 text index)
  "Return the code point of four hexadecimal digits at INDEX, and the next index."
  (let loop ((offset 0) (code 0))
    (if (= offset 4)
      (values code (+ index 4))
      (let* ((at (+ index offset))
             (ch (and (< at (string-length text)) (string-ref text at)))
             (digit (and ch (hex-digit ch))))
        (unless digit
          (json-fail (format #f "bad \\u escape at ~a" at)))
        (loop (+ offset 1) (+ (* code 16) digit))))))

(define (parse-string text index)
  "Read the string whose opening quote is just before INDEX, and its next index."
  (let loop ((index (+ index 1)) (chars '()))
    (if (>= index (string-length text))
      (json-fail "unterminated string")
      (let ((ch (string-ref text index)))
        (cond ((char=? ch #\")
               (values (list->string (reverse chars)) (+ index 1)))
              ((char=? ch #\\)
               (let ((escape (and (< (+ index 1) (string-length text))
                               (string-ref text (+ index 1)))))
                 (case escape
                   ((#\") (loop (+ index 2) (cons #\" chars)))
                   ((#\\) (loop (+ index 2) (cons #\\ chars)))
                   ((#\/) (loop (+ index 2) (cons #\/ chars)))
                   ((#\b) (loop (+ index 2) (cons (integer->char 8) chars)))
                   ((#\f) (loop (+ index 2) (cons (integer->char 12) chars)))
                   ((#\n) (loop (+ index 2) (cons #\newline chars)))
                   ((#\r) (loop (+ index 2) (cons #\return chars)))
                   ((#\t) (loop (+ index 2) (cons #\tab chars)))
                   ((#\u)
                    (call-with-values (lambda () (parse-hex4 text (+ index 2)))
                      (lambda (code next) (loop next (cons (integer->char code) chars)))))
                   (else (json-fail (format #f "bad escape at ~a" index))))))
              (else (loop (+ index 1) (cons ch chars))))))))

(define (parse-number text index)
  "Read the number that starts at INDEX, and its next index."
  (let* ((end (let loop ((at index))
                (if (and (< at (string-length text))
                      (memv (string-ref text at)
                            '(#\0 #\1 #\2 #\3 #\4 #\5 #\6 #\7 #\8 #\9
                              #\- #\+ #\. #\e #\E)))
                  (loop (+ at 1))
                  at)))
         (literal (substring text index end)))
    (values (or (string->number literal)
              (json-fail (format #f "bad number ~s" literal)))
            end)))

(define (parse-literal text index word value)
  "Read WORD at INDEX, and return VALUE with its next index."
  (if (string-prefix? word (substring text index (string-length text)))
    (values value (+ index (string-length word)))
    (json-fail (format #f "expected ~s at ~a" word index))))

(define (parse-object text index)
  "Read the object whose opening brace is just before INDEX, and its next index."
  (let loop ((index (skip-space text (+ index 1))) (pairs '()))
    (cond ((and (< index (string-length text))
             (char=? (string-ref text index) #\}))
           (values (reverse pairs) (+ index 1)))
          ((not (and (< index (string-length text))
                  (char=? (string-ref text index) #\")))
           (json-fail (format #f "expected a key at ~a" index)))
          (else
            (call-with-values (lambda () (parse-string text index))
              (lambda (key colon)
                ;; `let*' rebinds a name in order, and sift reads a
                ;; second binding of one name as a mistake in a form: the
                ;; names here say which step of the grammar each one is.
                (let* ((after-key (skip-space text colon))
                       (after-colon (expect text after-key '(#\:)))
                       (value-at (skip-space text after-colon)))
                  (call-with-values (lambda () (parse-value text value-at))
                    (lambda (value after)
                      (let* ((after (skip-space text after))
                             (pair (cons (string->symbol key) value)))
                        (cond ((and (< after (string-length text))
                                 (char=? (string-ref text after) #\,))
                               (loop (skip-space text (+ after 1))
                                     (cons pair pairs)))
                              ((and (< after (string-length text))
                                 (char=? (string-ref text after) #\}))
                               (values (reverse (cons pair pairs))
                                       (+ after 1)))
                              (else
                                (json-fail (format #f "expected , or } at ~a"
                                                   after))))))))))))))

(define (parse-array text index)
  "Read the array whose opening bracket is just before INDEX, and its next index."
  (let loop ((index (skip-space text (+ index 1))) (items '()))
    (if (and (< index (string-length text)) (char=? (string-ref text index) #\]))
      (values (list->vector (reverse items)) (+ index 1))
      (call-with-values (lambda () (parse-value text index))
        (lambda (value after)
          (let ((spaced (skip-space text after)))
            (cond ((and (< spaced (string-length text))
                     (char=? (string-ref text spaced) #\,))
                   (loop (skip-space text (+ spaced 1)) (cons value items)))
                  ((and (< spaced (string-length text))
                     (char=? (string-ref text spaced) #\]))
                   (values (list->vector (reverse (cons value items)))
                           (+ spaced 1)))
                  (else (json-fail (format #f "expected , or ] at ~a"
                                           spaced))))))))))

(define (parse-value text index)
  "Read one JSON value at INDEX, and return it with the index after it."
  (let ((spaced (skip-space text index)))
    (if (>= spaced (string-length text))
      (json-fail "unexpected end of input")
      (let ((ch (string-ref text spaced)))
        (case ch
          ((#\{) (parse-object text spaced))
          ((#\[) (parse-array text spaced))
          ((#\") (parse-string text spaced))
          ((#\t) (parse-literal text spaced "true" #t))
          ((#\f) (parse-literal text spaced "false" #f))
          ((#\n) (parse-literal text spaced "null" 'null))
          (else
            (if (or (char-numeric? ch) (memv ch '(#\- #\+)))
              (parse-number text spaced)
              (json-fail (format #f "unexpected ~s at ~a" ch spaced)))))))))

(define (json-read text)
  "Return the value TEXT holds as JSON, and raise an error when it is not JSON.

Trailing space is allowed and trailing content is not: a protocol that
answered with two values has answered with something the browser did not
ask for, and a reader that returned the first would silently drop the
second."
  (call-with-values (lambda () (parse-value text 0))
    (lambda (value index)
      (if (= (skip-space text index) (string-length text))
        value
        (json-fail (format #f "trailing content at ~a" index))))))

;;; ---- Writing ---------------------------------------------------------------

(define (write-escaped-string text)
  "Return TEXT as a JSON string, its quotes and escapes written out."
  (let ((out (open-output-string)))
    (display "\"" out)
    (string-for-each
     (lambda (ch)
       (case ch
         ((#\") (display "\\\"" out))
         ((#\\) (display "\\\\" out))
         ((#\newline) (display "\\n" out))
         ((#\return) (display "\\r" out))
         ((#\tab) (display "\\t" out))
         (else
           (if (< (char->integer ch) 32)
             (format out "\\u~4,'0x" (char->integer ch))
             (display ch out)))))
     text)
    (display "\"" out)
    (get-output-string out)))

(define (json-write value)
  "Return VALUE written as JSON.

Objects are alists whose keys are symbols or strings, arrays are vectors
and lists whose elements are not pairs, `null' is null, and a symbol that
is not `null' is a string -- which is how a driver names an engine
capability without quoting it at every call site."
  (define (key-string key)
    (cond ((symbol? key) (symbol->string key))
          ((string? key) key)
          (else (format #f "~a" key))))
  (let loop ((value value))
    (cond ((eq? value 'null) "null")
          ((eq? value #t) "true")
          ((eq? value #f) "false")
          ((number? value) (format #f "~a" value))
          ((string? value) (write-escaped-string value))
          ((symbol? value) (write-escaped-string (symbol->string value)))
          ((vector? value)
           (string-append "["
                          (string-join (map loop (vector->list value)) ",")
                          "]"))
          ((and (list? value) (every pair? value))
           (string-append "{"
                          (string-join
                           (map (lambda (pair)
                                  (string-append
                                   (write-escaped-string (key-string (car pair)))
                                   ":"
                                   (loop (cdr pair))))
                                value)
                           ",")
                          "}"))
          ((list? value)
           (string-append "[" (string-join (map loop value) ",") "]"))
          ((char? value) (write-escaped-string (string value)))
          (else (write-escaped-string (format #f "~a" value))))))

;;; ---- Reaching into a value -------------------------------------------------

(define (json-ref object key)
  "Return the value KEY names in OBJECT, or #f when it is not there.

OBJECT is an object (an alist) or an array (a vector), and `key' is a
symbol for an object or an exact integer for an array.  #f is also what a
key bound to false answers, so a caller that has to tell the two apart
asks (json-ref* object key 'absent)."
  (cond ((vector? object) (and (integer? key) (< -1 key (vector-length object))
                            (vector-ref object key)))
        ((json-object? object) (let ((pair (assq key object)))
                                 (if pair (cdr pair) #f)))
        (else #f)))

(define* (json-ref* object key #:optional (default #f))
  "Return the value KEY names in OBJECT, or DEFAULT when it is not there."
  (cond ((vector? object)
         (if (and (integer? key) (< -1 key (vector-length object)))
           (vector-ref object key)
           default))
        ((json-object? object) (let ((pair (assq key object)))
                                 (if pair (cdr pair) default)))
        (else default)))
