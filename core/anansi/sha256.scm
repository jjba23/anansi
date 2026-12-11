;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; SHA-256, in Scheme, for the one thing the core needs a digest for (README.org,
;; Section 11, task M4-02).
;;
;; The history file is written atomically -- a temporary file and a rename -- so a
;; torn write should be impossible.  "Should be" is not a property a reader can
;; trust: a full disk, a killed process or a filesystem that reordered the rename
;; can still leave a file whose text parses as a tree that is not the tree that
;; was written.  The digest in the envelope is what makes that difference
;; visible, and it is a digest the *core* computes, so the reader needs no
;; library that may be missing on the platform.
;;
;; *Why not libgcrypt or gnutls.*  Guile can be built with either, and this tree's
;; pinned environment has both -- but the core is the part that must run on a
;; machine with only Guile and guile-json, and a history file that could not be
;; read on such a machine would be a portability bug, not a crypto policy.  FIPS
;; is not a requirement here; integrity against accident is.
;;
;; *What this is not.*  It is not a signature and not a MAC: anyone who can write
;; the file can recompute the digest.  The file is protected by its mode (0600)
;; and by the session's directory, and the digest says "this is the text that was
;; written", not "this text came from anansi".
;;
;; The implementation follows FIPS 180-4, with the message schedule and the
;; compression function written as the standard states them.  Nothing here does
;; I/O, names an OS or depends on byte order.

(define-module (anansi sha256)
  #:declarative? #t
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-60)
  #:export (sha256
            sha256-hex
            sha256-file-digest))

;; The sixty-four round constants: the first thirty-two bits of the fractional
;; parts of the cube roots of the first sixty-four primes, as FIPS 180-4 §4.2.2
;; lists them.
(define %k
  #(#x428a2f98 #x71374491 #xb5c0fbcf #xe9b5dba5
    #x3956c25b #x59f111f1 #x923f82a4 #xab1c5ed5
    #xd807aa98 #x12835b01 #x243185be #x550c7dc3
    #x72be5d74 #x80deb1fe #x9bdc06a7 #xc19bf174
    #xe49b69c1 #xefbe4786 #x0fc19dc6 #x240ca1cc
    #x2de92c6f #x4a7484aa #x5cb0a9dc #x76f988da
    #x983e5152 #xa831c66d #xb00327c8 #xbf597fc7
    #xc6e00bf3 #xd5a79147 #x06ca6351 #x14292967
    #x27b70a85 #x2e1b2138 #x4d2c6dfc #x53380d13
    #x650a7354 #x766a0abb #x81c2c92e #x92722c85
    #xa2bfe8a1 #xa81a664b #xc24b8b70 #xc76c51a3
    #xd192e819 #xd6990624 #xf40e3585 #x106aa070
    #x19a4c116 #x1e376c08 #x2748774c #x34b0bcb5
    #x391c0cb3 #x4ed8aa4a #x5b9cca4f #x682e6ff3
    #x748f82ee #x78a5636f #x84c87814 #x8cc70208
    #x90befffa #xa4506ceb #xbef9a3f7 #xc67178f2))

;; The initial hash value: the first thirty-two bits of the fractional parts of
;; the square roots of the first eight primes (FIPS 180-4 §5.3.3).
(define %initial
  #(#x6a09e667 #xbb67ae85 #x3c6ef372 #xa54ff53a
    #x510e527f #x9b05688c #x1f83d9ab #x5be0cd19))

;; 32-bit arithmetic: Guile's integers are unbounded, so every result that the
;; standard says is a word is masked back to 32 bits.
(define %mask #xffffffff)

(define (u32 value)
  (bitwise-and value %mask))

(define (rotr value count)
  (u32 (bitwise-ior (ash value (- count))
                    (ash value (- 32 count)))))

(define (shr value count)
  (ash value (- count)))

;; ====== Padding and the message schedule ======

;; The message as the standard pads it: one 1 bit, then zeros, then the length in
;; bits as a 64-bit big-endian number, so the total is a multiple of 512 bits.
(define (pad-message message)
  (let* ((bytes (string->utf8 message))
         (length (bytevector-length bytes))
         (extra (- 64 (modulo (+ length 9) 64)))
         (padded (make-bytevector (+ length 1 extra 8) 0)))
    (bytevector-copy! bytes 0 padded 0 length)
    (bytevector-u8-set! padded length #x80)
    (let ((bits (* length 8)))
      (let loop ((index 0))
        (when (< index 8)
          (bytevector-u8-set! padded
                              (+ length 1 extra (- 7 index))
                              (bitwise-and (ash bits (* -8 index)) #xff))
          (loop (+ index 1)))))
    padded))

;; The sixteen words of one 512-bit block plus their expansion to sixty-four,
;; exactly as §6.2.2's first loop states.
(define (message-schedule block offset schedule)
  (let loop ((index 0))
    (when (< index 16)
      (vector-set! schedule index
                   (u32 (bitwise-ior
                         (ash (bytevector-u8-ref block (+ offset (* index 4))) 24)
                         (ash (bytevector-u8-ref block (+ offset (* index 4 1) 1)) 16)
                         (ash (bytevector-u8-ref block (+ offset (* index 4) 2)) 8)
                         (bytevector-u8-ref block (+ offset (* index 4) 3)))))
      (loop (+ index 1))))
  (let loop ((index 16))
    (when (< index 64)
      (let* ((before-15 (vector-ref schedule (- index 15)))
             (before-2 (vector-ref schedule (- index 2)))
             (s0 (bitwise-xor (rotr before-15 7)
                              (rotr before-15 18)
                              (shr before-15 3)))
             (s1 (bitwise-xor (rotr before-2 17)
                              (rotr before-2 19)
                              (shr before-2 10))))
        (vector-set! schedule index
                     (u32 (+ (vector-ref schedule (- index 16))
                             s0
                             (vector-ref schedule (- index 7))
                             s1)))
        (loop (+ index 1))))))

;; ====== The compression function ======

;; One 512-bit block, folded into H.  The eight working variables are the
;; standard's a..h and every addition is modulo 2^32.
(define (compress! hash block offset schedule)
  (message-schedule block offset schedule)
  (let ((a (vector-ref hash 0))
        (b (vector-ref hash 1))
        (c (vector-ref hash 2))
        (d (vector-ref hash 3))
        (e (vector-ref hash 4))
        (f (vector-ref hash 5))
        (g (vector-ref hash 6))
        (h (vector-ref hash 7)))
    (let loop ((index 0) (a a) (b b) (c c) (d d) (e e) (f f) (g g) (h h))
      (if (= index 64)
        (begin
          (vector-set! hash 0 (u32 (+ (vector-ref hash 0) a)))
          (vector-set! hash 1 (u32 (+ (vector-ref hash 1) b)))
          (vector-set! hash 2 (u32 (+ (vector-ref hash 2) c)))
          (vector-set! hash 3 (u32 (+ (vector-ref hash 3) d)))
          (vector-set! hash 4 (u32 (+ (vector-ref hash 4) e)))
          (vector-set! hash 5 (u32 (+ (vector-ref hash 5) f)))
          (vector-set! hash 6 (u32 (+ (vector-ref hash 6) g)))
          (vector-set! hash 7 (u32 (+ (vector-ref hash 7) h))))
        (let* ((big-s1 (bitwise-xor (rotr e 6) (rotr e 11) (rotr e 25)))
               (choose (bitwise-xor (bitwise-and e f)
                                    (bitwise-and (bitwise-not e) g)))
               (temp1 (u32 (+ h big-s1 choose (vector-ref %k index)
                              (vector-ref schedule index))))
               (big-s0 (bitwise-xor (rotr a 2) (rotr a 13) (rotr a 22)))
               (majority (bitwise-xor (bitwise-and a b)
                                      (bitwise-and a c)
                                      (bitwise-and b c)))
               (temp2 (u32 (+ big-s0 majority))))
          (loop (+ index 1)
                (u32 (+ temp1 temp2))
                a
                b
                c
                (u32 (+ d temp1))
                e
                f
                g))))))

;; ====== The digest ======

(define (sha256 message)
  "Return the SHA-256 digest of @var{message}, a string read as UTF-8, as bytes.

The answer is a 32-byte bytevector, which is what a binary format wants; a file's
envelope wants the hex spelling `sha256-hex' gives.

@example
(bytevector-length (sha256 \"abc\"))
@result{} 32
@end example"
  (unless (string? message)
    (scm-error 'sha256-error 'sha256 "a digest is of a string, not ~s"
               (list message) #f))
  (let* ((padded (pad-message message))
         (bytes (bytevector-length padded))
         (hash (let ((copy (make-vector 8 0)))
                 (vector-copy! copy 0 %initial)
                 copy))
         (schedule (make-vector 64 0)))
    (let loop ((offset 0))
      (when (< offset bytes)
        (compress! hash padded offset schedule)
        (loop (+ offset 64))))
    (let ((digest (make-bytevector 32 0)))
      (let loop ((index 0))
        (when (< index 8)
          (let ((word (vector-ref hash index)))
            (bytevector-u8-set! digest (* index 4)
                                (bitwise-and (ash word -24) #xff))
            (bytevector-u8-set! digest (+ (* index 4) 1)
                                (bitwise-and (ash word -16) #xff))
            (bytevector-u8-set! digest (+ (* index 4) 2)
                                (bitwise-and (ash word -8) #xff))
            (bytevector-u8-set! digest (+ (* index 4) 3)
                                (bitwise-and word #xff)))
          (loop (+ index 1))))
      digest)))

(define (sha256-hex message)
  "Return the SHA-256 digest of @var{message} as sixty-four lower-case hex digits.

The spelling is fixed so that a file written by one run is byte-identical to the
same file written by another, and so that a test can compare a digest with the
vector FIPS 180-4 publishes.

@example
(sha256-hex \"abc\")
@result{} \"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"
@end example"
  (let ((digest (sha256 message)))
    (string-concatenate
     (map (lambda (index)
            (let ((hex (string-downcase
                        (number->string (bytevector-u8-ref digest index) 16))))
              (if (= (string-length hex) 1) (string-append "0" hex) hex)))
          (iota (bytevector-length digest))))))

(define (sha256-file-digest text)
  "Return @code{\"sha256:<hex>\"} for @var{text}, the form the history envelope stores.

The prefix is part of the value: a later envelope may name another digest and a
reader must not have to guess which one it is looking at.  The digest is of the
exact text, not of a re-read datum, so it detects a change of whitespace as well
as a change of a title.
"
  (string-append "sha256:" (sha256-hex text)))
