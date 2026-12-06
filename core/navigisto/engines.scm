;; navigisto -- the engine names the protocol defines
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The closed vocabulary of `protocol/schema.json' `$defs.engine': the names a
;; `view.create' may ask for, a `hello-ack' may announce and a buffer may record.
;;
;; It is its own module because three layers need the same answer for different
;; reasons: the buffer refuses a name it cannot honestly own, the interactive
;; `engine' kind refuses an answer before a command sends anything, and the
;; transport refuses a `hello-ack' that names an engine no adapter could be.  A
;; copy in each place would be three chances to drift; a copy in `(navigisto
;; buffer)' would make the transport depend on a record it never reads.
;;
;; A new engine is a schema change, an adapter and a line here, in that order.
;; The core still never branches on which name it holds (Section 3.2): this list
;; answers "is this a name the protocol has?", not "can this host drive it?".

(define-module (navigisto engines)
  #:declarative? #t
  #:export (engine-names
            engine-name?))

;; The names, in the schema's order.  The order is part of the value: a refusal
;; and a future completion list read better when they name the engines the
;; protocol names, rather than whatever order a hash table happened to keep.
(define engine-names
  '("chromium" "webkit" "servo" "mock"))

(define (engine-name? value)
  "Return @code{#t} when @var{value} is an engine name the protocol defines.

The vocabulary is @code{engine-names}, which is the schema's
@code{$defs.engine}: @code{chromium}, @code{webkit}, @code{servo} and
@code{mock}.  A name outside it is not an engine this browser may ask a host
for, record in a buffer or read from a handshake, and refusing it here is what
keeps an invalid @code{view.create} from being written at all."
  (and (string? value) (member value engine-names) #t))
