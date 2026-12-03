;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The version is written by hand here once.  Everything else that names it is
;;; a copy -- the release notes, the four packaging recipes, the Nix and Guix
;;; definitions -- and `maak sync-version' writes this file's version into them
;;; by a pattern rather than by a line number, so each copy keeps its own
;;; wording around the number.
;;;
;;; The module carries no dependency beyond (ice-9 format), because a program
;;; asked for its version must answer on a machine where nothing else of the
;;; browser is installed yet.

;;; Code:

(define-module (navigisto version)
  #:use-module (ice-9 format)
  #:export (navigisto-version
            navigisto-home-page
            navigisto-copyright
            print-version))

(define navigisto-version "0.4.0")

(define navigisto-home-page "https://github.com/jjba23/navigisto")

(define navigisto-copyright
  "Copyright © 2026 Josep Bigorra <jjbigorra@gmail.com>")

(define (print-version)
  "Print the version, the licence and the homepage, one per line.

This is what `navigisto --version' prints and what `maak version' prints: one
answer, from one place, so the two can never come to say different things."
  (format #t "navigisto ~a~%" navigisto-version)
  (format #t "MIT licensed~%")
  (format #t "~a~%" navigisto-home-page))
