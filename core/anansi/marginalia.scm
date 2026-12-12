;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Marginalia: the annotation vocabulary a prompt row carries beside its
;; title (the equivalent of Emacs's marginalia, for anansi's prompt buffer).
;;
;; An annotation is short, comparable text: the key a command runs on, the
;; folder a bookmark sits in, the size of a download, the site a visit belongs
;; to.  The prompt keeps it on the row, the orderless matcher searches it, and
;; the chrome draws it after the detail.  These procedures only format; a
;; command decides what is worth showing, because it is the command that knows
;; its rows.

(define-module (anansi marginalia)
  #:declarative? #t
  #:use-module (srfi srfi-1)
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-13)
  #:export (marginalia-join
            marginalia-truncate
            marginalia-bytes
            marginalia-count
            marginalia-domain
            marginalia-keys))

(define (refuse procedure message . arguments)
  (apply scm-error 'marginalia-error procedure message arguments (list #f)))

;; The separator between two parts of an annotation.  A middle dot reads as a
;; list of facts and does not look like the em dash that joins a row's detail.
(define %separator " · ")

(define (marginalia-join parts)
  "Join PARTS into one annotation, leaving out empty parts.

PARTS is a list of strings or @code{#f}; a @code{#f} or empty string is a fact
the row does not have, not an empty slot in the sentence.  Two parts are joined
with a middle dot, as in @code{\"C-x C-f · URL\"}."
  (unless (list? parts)
    (refuse 'marginalia-join "an annotation's parts are a list, not ~s" parts))
  (let ((parts (filter (lambda (part)
                         (and (string? part) (not (string-null? part))))
                       parts)))
    (string-join parts %separator)))

(define (marginalia-truncate text width)
  "Return TEXT cut to WIDTH characters, with an ellipsis when it was cut.

WIDTH is a positive whole number.  The ellipsis is part of the width, so an
annotation column stays the width its caller asked for.  A string that already
fits is returned unchanged."
  (unless (string? text)
    (refuse 'marginalia-truncate "a truncated annotation is a string, not ~s" text))
  (unless (and (integer? width) (> width 0))
    (refuse 'marginalia-truncate "an annotation's width is positive, not ~s" width))
  (if (<= (string-length text) width)
    text
    (string-append (substring text 0 (max 0 (- width 1))) "…")))

(define (marginalia-bytes count)
  "Return COUNT bytes as a short annotation: @code{512 B}, @code{1.5 KiB}.

COUNT is a whole number of bytes, as the host reported it.  The unit grows to
KiB, MiB and GiB; one decimal is enough to tell two files apart without turning
an annotation into a measurement."
  (unless (and (integer? count) (>= count 0))
    (refuse 'marginalia-bytes "a byte count is a whole number, not ~s" count))
  (let loop ((value count) (unit 0))
    (if (and (>= value 1024) (< unit 3))
      (loop (/ value 1024.0) (+ unit 1))
      (if (= unit 0)
        (format #f "~a B" count)
        (format #f "~,1f ~a" value
                (list-ref '("B" "KiB" "MiB" "GiB") unit))))))

(define (marginalia-count count singular plural)
  "Return COUNT with the word for it: @code{1 visit}, @code{3 visits}."
  (unless (and (integer? count) (>= count 0))
    (refuse 'marginalia-count "a count is a whole number, not ~s" count))
  (format #f "~a ~a" count (if (= count 1) singular plural)))

(define (marginalia-domain url)
  "Return the site part of URL, for an annotation: @code{example.org}.

The scheme, a path, a query and a fragment are left out, so a row's detail can
show the whole address while its annotation says which site it belongs to.  An
address with no host, such as an empty string, answers an empty string; the
caller decides whether to leave it out with @code{marginalia-join}."
  (unless (string? url)
    (refuse 'marginalia-domain "a domain is read from a string, not ~s" url))
  (let* ((trimmed (string-trim-both url))
         (scheme-end (string-contains trimmed "://"))
         (after-scheme (if scheme-end
                         (substring trimmed (+ scheme-end 3) (string-length trimmed))
                         trimmed))
         (host
          (let loop ((characters (string->list after-scheme)) (out '()))
            (cond
              [(null? characters) (list->string (reverse out))]
              [(memv (car characters) '(#\/ #\? #\# #\:))
               (list->string (reverse out))]
              [else (loop (cdr characters) (cons (car characters) out))]))))
    (if (string-prefix? "www." host)
      (substring host 4 (string-length host))
      host)))

(define (marginalia-keys keys)
  "Return KEYS as one annotation, separated by commas: @code{C-x C-f, F5}.

KEYS is a list of canonical key sequences.  A command with no binding answers
an empty string, which @code{marginalia-join} leaves out."
  (unless (list? keys)
    (refuse 'marginalia-keys "a command's keys are a list, not ~s" keys))
  (string-join (filter (lambda (key)
                         (and (string? key) (not (string-null? key))))
                       keys)
               ", "))
