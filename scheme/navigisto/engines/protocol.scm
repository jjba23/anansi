;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The two things every socket engine says the same way: the number that
;;; names a request, and the call that sends one to the Rust host.  A
;;; counter shared by every engine is still a number no two requests
;;; share, and a second copy of the call is a second error to keep in
;;; step with the first.

;;; Code:

(define-module (navigisto engines protocol)
  #:use-module (navigisto wire)
  #:export (next-identifier!
            host-call))

(define *identifier* (make-parameter 0))

(define (next-identifier!)
  "Return the next request number, counting from one."
  (*identifier* (+ 1 (*identifier*)))
  (*identifier*))

(define* (host-call host method params)
  "Send METHOD to the Rust host HOST and return its value, or raise its reason."
  (call-with-values (lambda () (wire-call host method params))
    (lambda (ok? value)
      (if ok? value (error "navigisto: the host failed" value)))))
