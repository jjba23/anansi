;; anansi -- the visit delta the host's index is built from, spec for the
;; `tree.append` event a session sends (README.org, Section 11, task M4-03)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Section 4.5's rule 3 splits one tree between two owners: the core writes the
;; tree, the host writes the index, and the only path between them is a delta.
;; This spec is that path in the core's words: a navigation is one `tree.append`
;; event carrying one tuple in the index's column order, a branch records its
;; parent, and a merged navigation states the same row with its count raised, so
;; the host's upsert is an update rather than a second bookmark or a second visit.
;;
;; The tuple is positional and exactly eight long, because it is one row of the
;; table the host owns; a test that read it by name would not notice the day the
;; order changed.

(define-module (veritas unit host-index)
  #:use-module (veritas veritas)
  #:use-module (anansi session)
  #:use-module (anansi history)
  #:use-module (anansi buffer)
  #:use-module (ice-9 format)
  #:use-module (json)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; A session over a host that records what it is told and answers the one result
;; the core keeps: a view handle for `view.create'.  Everything else answers the
;; empty object, which is what the real host answers.
(define (recording-session recorded)
  (make-session #:request (lambda (method parameters)
                            (vector-set! recorded 0
                                         (cons (cons method parameters)
                                               (vector-ref recorded 0)))
                            (if (equal? method "view.create")
                              (list (cons "view" "v1"))
                              '()))
                #:close (lambda () #t)
                #:send (lambda (message)
                         (vector-set! recorded 1
                                      (cons message (vector-ref recorded 1))))))

(define (sent recorded)
  (reverse (vector-ref recorded 1)))

(define (appends recorded)
  (filter (lambda (message)
            (equal? "tree.append" (assoc-ref message "event")))
          (sent recorded)))

;; The one tuple of the newest append, as a list.
(define (newest-node recorded)
  (let* ((event (car (reverse (appends recorded))))
         (nodes (assoc-ref event "nodes")))
    (vector->list (vector-ref nodes 0))))

(define host-index-suite
  (suite "a navigation is a visit tree delta the host can index"
    (test "a navigation sends one tree.append with the visit's own tuple"
      (let* ((recorded (vector '() '()))
             (session (recording-session recorded)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (assert-equal #:expect 1
          #:got (length (appends recorded))
          #:name "one navigation is one delta")
        (let ((event (car (appends recorded))))
          (assert-equal #:expect "visit"
            #:got (assoc-ref event "tree")
            #:name "the event names the tree it appends to"))
        (let ((node (newest-node recorded)))
          (assert-equal #:expect 8
            #:got (length node)
            #:name "the tuple has the index's eight columns")
          (assert-equal #:expect 1
            #:got (list-ref node 0)
            #:name "the id is the tree's own")
          (assert-equal #:expect 'null
            #:got (list-ref node 1)
            #:name "a first page is a root, which the wire spells null")
          (assert-equal #:expect "https://example.org/"
            #:got (list-ref node 2)
            #:name "the URL is the one that was visited")
          (assert-equal #:expect "https://example.org/"
            #:got (list-ref node 3)
            #:name "the canonical URL is the merge key")
          (assert-equal #:expect ""
            #:got (list-ref node 4)
            #:name "a title the page has not reported is the empty string")
          (assert-true (integer? (list-ref node 5))
            #:name "the time is a whole number of seconds")
          (assert-equal #:expect "chromium"
            #:got (list-ref node 6)
            #:name "the engine is the engine's name")
          (assert-equal #:expect 1
            #:got (list-ref node 7)
            #:name "a fresh visit has one visit"))))

    (test "a navigation from a page records its parent"
      (let* ((recorded (vector '() '()))
             (session (recording-session recorded)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'open-url (list "https://example.org/a"))
        (let ((node (newest-node recorded)))
          (assert-equal #:expect 1
            #:got (list-ref node 1)
            #:name "the second page hangs from the first")
          (assert-equal #:expect 2
            #:got (list-ref node 0)
            #:name "and it is the tree's second node"))))

    (test "a merged navigation states the same row with its count raised"
      (let* ((recorded (vector '() '()))
             (session (recording-session recorded)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'open-url (list "HTTPS://EXAMPLE.ORG:443/"))
        (let ((node (newest-node recorded)))
          (assert-equal #:expect 1
            #:got (list-ref node 0)
            #:name "the merged navigation is the same node")
          (assert-equal #:expect 2
            #:got (list-ref node 7)
            #:name "the count the index stores rises")
          (assert-equal #:expect "https://example.org/"
            #:got (list-ref node 2)
            #:name "the row keeps the address the node was first visited at"))))

    (test "a root's parent is the wire's null, not the boolean #f"
      ;; The bug this pins: Scheme's `#f' encodes as JSON `false', and a host
      ;; that expected `null' refused the whole event and disconnected the core
      ;; on the first navigation.  The tuple is asserted in memory above; this
      ;; test asserts the line a host would actually read.
      (let* ((recorded (vector '() '()))
             (session (recording-session recorded)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (let ((line (scm->json-string (car (appends recorded)))))
          (assert-true (and (string-contains line "\"nodes\":[[1,null,") #t)
            #:name "the root's parent is spelled null")
          (assert-equal #:expect #f
            #:got (string-contains line "\"nodes\":[[1,false,")
            #:name "and never false, which the host refuses"))))))

(define (spec)
  (veritas-run host-index-suite))
