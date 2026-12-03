;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The small answers every spec asks its own page for.  They live here
;;; so that a change to one is a change a reader makes once, rather than
;;; five copies of a predicate that can disagree.

;;; Code:

(define-module (veritas support)
  #:use-module (srfi srfi-13)
  #:export (contains?))

(define (contains? text needle)
  "Return #t when TEXT holds NEEDLE."
  (not (eq? #f (string-contains text needle))))
