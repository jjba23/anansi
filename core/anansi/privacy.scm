;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; What a site may do, and for how long (README.md, the object model and the testing and CI
;; chapter; task
;; M5-01 and M5-02).
;;
;; A browser asks a person before it opens a camera, reads a location or shows a
;; notification.  The answer belongs to the *origin* and the *kind*, not to the
;; page, the tab or the engine: two tabs of one site get one answer, and a second
;; engine gets the same answer because the decision is the core's.  This module is
;; that value.  It is pure: it reads no clock, opens no file and names no engine.
;; A caller passes the seconds when a decision expires, and `(anansi file)' is
;; what writes the small file the next run reads.
;;
;; *Three durations.*  `once' answers the request in hand and is consumed by
;; `permission-answer!'; `session' lasts while the store lives; `always' is the
;; one a run writes to disk.  A denial has the same durations, because "no, not
;; this time" and "never ask me again" are different answers.
;;
;; *Certificate exceptions are not a bypass.*  An exception names one https
;; origin and one expiry.  There is no flag that turns verification off for every
;; host, no wildcard, and no way to store an exception without an expiry.  A caller
;; asks `certificate-exception-valid?' with the current time; an expired exception
;; answers #f and the engine verifies the certificate again.
;;
;; *The file is an envelope.*  Permissions with the `always' duration and every
;; certificate exception are written as one s-expression with a version and a
;; SHA-256 digest, using `write-atomic-file!' so a torn save leaves the previous
;; file.  A reader refuses a digest that does not match and `load-privacy-file'
;; answers an empty store for a bad file, because a browser must start even when
;; its privacy file is damaged.  The bad file is left where it is.
;;
;; Nothing here runs on a frame or an input path, and nothing here knows which
;; engine is attached (invariants 2 and 6).

(define-module (anansi privacy)
  #:declarative? #t
  #:use-module (anansi file)
  #:use-module (anansi sha256)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:use-module (web uri)
  #:export (permission-kinds
            permission-kind?
            permission-durations
            permission-duration?
            permission-verdicts
            permission-verdict?
            url-origin
            permission?
            permission-origin
            permission-kind
            permission-verdict
            permission-duration
            make-privacy-store
            privacy-store?
            permission-grant!
            permission-deny!
            permission-revoke!
            permission-revoke-origin!
            permission-entry
            permission-answer!
            permission-entries
            certificate-exception?
            certificate-exception-origin
            certificate-exception-expiry
            certificate-exception-add!
            certificate-exception-remove!
            certificate-exception-valid?
            certificate-exception-entries
            privacy-file-version
            privacy-file-datum
            privacy-file-text
            write-privacy-file!
            read-privacy-file
            load-privacy-file
            default-privacy-file))

;; ====== Refusing, not guessing ======

;; Raise a `privacy-error' naming this layer's procedure and the value it could
;; not accept.  The key is its own so a command catches a privacy refusal and not
;; every error in the program.
(define (refuse procedure message . arguments)
  (apply scm-error 'privacy-error procedure message arguments (list #f)))

;; The sentence a system or reader error's arguments spell, or a fallback when
;; they do not carry one.  It is shared by the file reader's two catches so the
;; two refusals cannot disagree about how they quote the operating system.
(define (system-sentence arguments fallback)
  (if (and (>= (length arguments) 2) (string? (cadr arguments)))
    (apply format #f (cadr arguments) (caddr arguments))
    fallback))

;; ====== The vocabulary ======

;; The kinds a page may ask for.  The list is closed and it is the browser's, not
;; an engine's: an adapter maps its own enum to these names, and an adapter that
;; asks for a kind outside the list is refused where the request enters the core.
(define %permission-kinds
  '(camera microphone geolocation notifications clipboard-read fullscreen
           pointer-lock downloads))

(define (permission-kinds)
  "Return the permission kinds a site may ask for, in a stable order.

The names are symbols: @code{camera}, @code{microphone}, @code{geolocation},
@code{notifications}, @code{clipboard-read}, @code{fullscreen},
@code{pointer-lock} and @code{downloads}.  The list is the engine-neutral
vocabulary the engine adapter maps its own permission enum to; the core never
sees an engine-specific number.

@example
(permission-kinds)
@result{} (camera microphone geolocation notifications clipboard-read
           fullscreen pointer-lock downloads)
@end example"
  %permission-kinds)

(define (permission-kind? value)
  "Return @code{#t} when @var{value} is one of `permission-kinds'."
  (and (memq value %permission-kinds) #t))

;; How long a decision lasts.  `once` is consumed by the first answer, `session`
;; by the end of the store's life, and `always` is written to the privacy file.
(define %permission-durations
  '(once session always))

(define (permission-durations)
  "Return the durations a permission decision may have.

@code{once} answers one request, @code{session} lasts until this session ends,
and @code{always} is the one persistence keeps.

@example
(permission-durations)
@result{} (once session always)
@end example"
  %permission-durations)

(define (permission-duration? value)
  "Return @code{#t} when @var{value} is one of `permission-durations'."
  (and (memq value %permission-durations) #t))

(define %permission-verdicts
  '(allow deny))

(define (permission-verdicts)
  "Return the two answers a permission decision may hold: @code{allow} and
@code{deny}."
  %permission-verdicts)

(define (permission-verdict? value)
  "Return @code{#t} when @var{value} is @code{allow} or @code{deny}."
  (and (memq value %permission-verdicts) #t))

;; ====== One origin ======

;; A canonical origin is a scheme, a host and a non-default port.  The host and
;; the scheme are lower-cased because origins compare case-insensitively; the
;; path, query, fragment, credentials and a default port are removed because two
;; pages of one site have one origin.  Only http and https are origins here: a
;; `file:` URL has no site to ask, and a certificate exception for one would be a
;; sentence about nothing.
(define (url-origin value)
  "Return the origin of @var{value}, or @code{#f} when it is not an http(s) URL.

The origin is @code{scheme://host[:port]}: the scheme and host are lower-cased,
an explicit default port is dropped, and the path, query, fragment and user
information are not part of it.  An origin is what a permission decision and a
certificate exception are keyed by, so two pages of one site share one answer.

@example
(url-origin @code{https://Example.COM:443/a?q=1})
@result{} @code{https://example.com}
@end example"
  (and (string? value)
    (let ((uri (false-if-exception (string->uri value))))
      (and uri
        (let* ((scheme (and (uri-scheme uri)
                         (string-downcase (symbol->string (uri-scheme uri)))))
               (host (uri-host uri))
               (port (uri-port uri)))
          (and (member scheme '("http" "https"))
            (string? host)
            (not (string-null? host))
            (let* ((default (if (string=? scheme "https") 443 80))
                   (host-name (string-downcase host))
                   (bracketed (if (string-contains host-name ":")
                                (string-append "[" host-name "]")
                                host-name)))
              (string-append scheme "://" bracketed
                             (if (or (not port) (= port default))
                               ""
                               (format #f ":~a" port))))))))))

(define (require-origin procedure value)
  (or (url-origin value)
    (refuse procedure
            "~s is not an http or https origin a site can be asked about"
            value)))

(define (require-permission-kind procedure value)
  (unless (permission-kind? value)
    (refuse procedure
            "a permission kind is one of ~s, not ~s"
            %permission-kinds
            value))
  value)

(define (require-duration procedure value)
  (unless (permission-duration? value)
    (refuse procedure
            "a permission duration is one of ~s, not ~s"
            %permission-durations
            value))
  value)

(define (require-verdict procedure value)
  (unless (permission-verdict? value)
    (refuse procedure
            "a permission answer is one of ~s, not ~s"
            %permission-verdicts
            value))
  value)

;; ====== One decision ======

(define-record-type <permission>
  (%make-permission origin kind verdict duration)
  %permission?
  (origin %permission-origin)
  (kind %permission-kind)
  (verdict %permission-verdict)
  (duration %permission-duration))

(define (permission? value)
  "Return @code{#t} when @var{value} is a stored permission decision."
  (%permission? value))

(define (permission-origin permission)
  "Return the canonical origin @var{permission} is about."
  (%permission-origin permission))

(define (permission-kind permission)
  "Return the permission @var{permission} answers, one of `permission-kinds'."
  (%permission-kind permission))

(define (permission-verdict permission)
  "Return @var{permission}'s verdict: @code{allow} or @code{deny}."
  (%permission-verdict permission))

(define (permission-duration permission)
  "Return how long @var{permission} lasts: @code{once}, @code{session} or @code{always}."
  (%permission-duration permission))

(define (permission-key origin kind)
  (cons origin kind))

(define (permission-less? left right)
  (let ((left-origin (permission-origin left))
        (right-origin (permission-origin right)))
    (cond
      [(string<? left-origin right-origin) #t]
      [(string<? right-origin left-origin) #f]
      [else (string<? (symbol->string (permission-kind left))
                      (symbol->string (permission-kind right)))])))

(define (permission-entries-from hash)
  (sort (hash-map->list (lambda (key value) value) hash) permission-less?))

;; ====== One certificate exception ======

(define-record-type <certificate-exception>
  (%make-certificate-exception origin expires-at)
  %certificate-exception?
  (origin %certificate-exception-origin)
  (expires-at %certificate-exception-expiry))

(define (certificate-exception? value)
  "Return @code{#t} when @var{value} is a certificate exception."
  (%certificate-exception? value))

(define (certificate-exception-origin exception)
  "Return the origin @var{exception} accepts a certificate for."
  (%certificate-exception-origin exception))

(define (certificate-exception-expiry exception)
  "Return @var{exception}'s expiry time, or @code{#f} when it never expires."
  (%certificate-exception-expiry exception))

;; ====== The store ======

(define-record-type <privacy-store>
  (%make-privacy-store permissions certificates)
  %privacy-store?
  ;; A hash keyed by `(origin . kind)` with `equal?`: an origin is a string and
  ;; a kind is a symbol, and the pair is the whole identity of a decision.
  (permissions %privacy-permissions)
  ;; A hash keyed by the origin string.  One exception per origin is the rule:
  ;; two exceptions for one host would be two expiry questions with one answer.
  (certificates %privacy-certificates))

(define (privacy-store? value)
  "Return @code{#t} when @var{value} is a privacy store."
  (%privacy-store? value))

(define (make-privacy-store)
  "Return an empty privacy store.

The store holds permission decisions and certificate exceptions in memory.  It
starts with no file; `write-privacy-file!' writes it and `load-privacy-file'
reads one, and a command decides when a change is worth saving.

@example
(privacy-store? (make-privacy-store))
@result{} #t
@end example"
  (%make-privacy-store (make-hash-table) (make-hash-table)))

(define (require-store procedure value)
  (unless (privacy-store? value)
    (refuse procedure "a privacy store is expected here, not ~s" value))
  value)

;; ====== Permissions ======

(define (permission-grant! store origin kind duration)
  "Allow the @var{kind} permission for @var{origin} in @var{store}.

@var{origin} is a URL or a canonical origin; it is reduced with `url-origin', so
a path or a default port does not make a second decision for one site.
@var{duration} is one of `permission-durations'.  A grant replaces a previous
decision for the same origin and kind, so changing one's mind is one call and one
row.  The new decision is returned.

@example
(permission-grant! store https://example.org/ 'camera 'session)
@end example"
  (require-store 'permission-grant! store)
  (require-permission-kind 'permission-grant! kind)
  (require-duration 'permission-grant! duration)
  (let* ((origin (require-origin 'permission-grant! origin))
         (permission (%make-permission origin kind 'allow duration)))
    (hash-set! (%privacy-permissions store) (permission-key origin kind) permission)
    permission))

(define (permission-deny! store origin kind duration)
  "Deny the @var{kind} permission for @var{origin} in @var{store}.

A denial has the same durations as a grant: `once` refuses one request,
`session` refuses until the store ends, and `always` is saved.  The new decision
is returned.

@example
(permission-deny! store https://example.org/ 'geolocation 'always)
@end example"
  (require-store 'permission-deny! store)
  (require-permission-kind 'permission-deny! kind)
  (require-duration 'permission-deny! duration)
  (let* ((origin (require-origin 'permission-deny! origin))
         (permission (%make-permission origin kind 'deny duration)))
    (hash-set! (%privacy-permissions store) (permission-key origin kind) permission)
    permission))

(define (permission-revoke! store origin kind)
  "Remove the decision for @var{kind} at @var{origin} and answer whether one was there.

After a revoke the next request asks again.  A revoke that found nothing answers
@code{#f} rather than pretending it changed a decision.
"
  (require-store 'permission-revoke! store)
  (require-permission-kind 'permission-revoke! kind)
  (let* ((origin (require-origin 'permission-revoke! origin))
         (key (permission-key origin kind)))
    (if (hash-ref (%privacy-permissions store) key)
      (begin
        (hash-remove! (%privacy-permissions store) key)
        #t)
      #f)))

(define (permission-revoke-origin! store origin)
  "Remove every permission decision for @var{origin} and answer how many went.

This is the forget this site control: it touches no other origin and no
certificate exception, which is a different decision with its own command.

@example
(permission-revoke-origin! store https://example.org/)
@result{} 2
@end example"
  (require-store 'permission-revoke-origin! store)
  (let* ((origin (require-origin 'permission-revoke-origin! origin))
         (keys (filter (lambda (key) (string=? (car key) origin))
                       (hash-map->list (lambda (key value) key)
                                       (%privacy-permissions store)))))
    (for-each (lambda (key) (hash-remove! (%privacy-permissions store) key)) keys)
    (length keys)))

(define (permission-entry store origin kind)
  "Return the decision @var{store} holds for @var{origin} and @var{kind}, or @code{#f}.

The entry is returned without consuming a `once` decision; `permission-answer!`
is the request path and does consume it.
"
  (require-store 'permission-entry store)
  (require-permission-kind 'permission-entry kind)
  (let* ((origin (require-origin 'permission-entry origin)))
    (hash-ref (%privacy-permissions store) (permission-key origin kind))))

(define (permission-answer! store origin kind)
  "Answer whether @var{origin} may use @var{kind}, consuming a `once` decision.

The answer is @code{allow}, @code{deny} or @code{#f} when there is no decision
and the caller must ask.  A `once` decision is removed by this call, whichever
way it answered; `session` and `always` stay.

@example
(permission-answer! store https://example.org/ 'camera)
@result{} allow
@end example"
  (require-store 'permission-answer! store)
  (let ((permission (permission-entry store origin kind)))
    (and permission
      (let ((verdict (permission-verdict permission)))
        (when (eq? (permission-duration permission) 'once)
          (hash-remove! (%privacy-permissions store)
                        (permission-key (permission-origin permission)
                                        (permission-kind permission))))
        verdict))))

(define (permission-entries store)
  "Return every permission decision in @var{store}, sorted by origin and kind.

The order is stable, which is what makes a prompt, a report and a test compare
the same list.
"
  (require-store 'permission-entries store)
  (permission-entries-from (%privacy-permissions store)))

;; ====== Certificate exceptions ======

(define (require-https-origin procedure value)
  (let ((origin (require-origin procedure value)))
    (unless (string-prefix? "https://" origin)
      (refuse procedure
              "a certificate exception is for an https origin, and ~s is not one"
              origin))
    origin))

(define (certificate-exception-add! store origin expires-at)
  "Grant an expiring certificate exception for @var{origin} in @var{store}.

@var{origin} must be an https URL or origin; @var{expires-at} is a whole number
of seconds since the epoch and must be positive.  There is no global bypass and
no wildcard: one origin, one expiry, one exception.  Adding a second exception
for the same origin replaces the first, so two expiry answers cannot disagree.
The record is returned.

@example
(certificate-exception-add! store @code{https://self-signed.example/} 1767225600)
@end example"
  (require-store 'certificate-exception-add! store)
  (let* ((origin (require-https-origin 'certificate-exception-add! origin)))
    (unless (and (integer? expires-at) (> expires-at 0))
      (refuse 'certificate-exception-add!
              "a certificate exception expires at a positive whole number of seconds, not ~s"
              expires-at))
    (let ((exception (%make-certificate-exception origin expires-at)))
      (hash-set! (%privacy-certificates store) origin exception)
      exception)))

(define (certificate-exception-remove! store origin)
  "Remove the certificate exception for @var{origin} and answer whether one was there."
  (require-store 'certificate-exception-remove! store)
  (let* ((origin (require-https-origin 'certificate-exception-remove! origin)))
    (if (hash-ref (%privacy-certificates store) origin)
      (begin
        (hash-remove! (%privacy-certificates store) origin)
        #t)
      #f)))

(define (certificate-exception-valid? store origin now)
  "Return @code{#t} when @var{origin} has an exception that has not expired at @var{now}.

@var{now} is a whole number of seconds.  An exception that expires at exactly
@var{now} is not valid: a deadline that has arrived is over.  An expired entry is
left in the store so a report can say what expired; it never answers @code{#t}.
"
  (require-store 'certificate-exception-valid? store)
  (unless (integer? now)
    (refuse 'certificate-exception-valid?
            "a certificate check is at a whole number of seconds, not ~s"
            now))
  (let* ((origin (require-https-origin 'certificate-exception-valid? origin))
         (exception (hash-ref (%privacy-certificates store) origin)))
    (and exception (< now (certificate-exception-expiry exception)) #t)))

(define (certificate-exception-entries store)
  "Return every certificate exception in @var{store}, sorted by origin."
  (require-store 'certificate-exception-entries store)
  (sort (hash-map->list (lambda (origin exception) exception)
                        (%privacy-certificates store))
        (lambda (left right)
          (string<? (certificate-exception-origin left)
                    (certificate-exception-origin right)))))

;; ====== The file's datum ======

(define %file-version
  1)

(define (privacy-file-version)
  "Return the privacy file version this module writes and reads.

Version 1 holds a list of permissions and a list of certificate exceptions.
@example
(privacy-file-version)
@result{} 1
@end example"
  %file-version)

(define (permission->datum permission)
  (list 'permission
        (list 'origin (permission-origin permission))
        (list 'kind (permission-kind permission))
        (list 'verdict (permission-verdict permission))
        (list 'duration (permission-duration permission))))

(define (certificate->datum exception)
  (list 'certificate
        (list 'origin (certificate-exception-origin exception))
        (list 'expires-at (certificate-exception-expiry exception))))

(define (privacy-datum store)
  (list (list 'permissions
              (map permission->datum
                   (filter (lambda (permission)
                             (eq? (permission-duration permission) 'always))
                           (permission-entries store))))
        (list 'certificates
              (map certificate->datum (certificate-exception-entries store)))))

;; The text the digest covers.  `write` and not `pretty-print`: the digest must
;; be over one deterministic string, or a formatter would invalidate a file.
(define (privacy-datum-text datum)
  (with-output-to-string (lambda () (write datum))))

(define (privacy-file-datum store)
  "Return @var{store} as the privacy file's envelope datum.

The envelope is @code{(anansi-privacy-file (version 1) (digest sha256:...))
(privacy ...))}.  Only permissions with the `always` duration are written;
`once` and `session` decisions belong to the run that made them.
"
  (require-store 'privacy-file-datum store)
  (let ((datum (privacy-datum store)))
    (list 'anansi-privacy-file
          (list 'version %file-version)
          (list 'digest (sha256-file-digest (privacy-datum-text datum)))
          (list 'privacy datum))))

(define %header
  (string-append
   ";; anansi privacy -- version " (number->string %file-version) ".\n"
   ";;\n"
   ";; Permissions a person chose to remember, and expiring certificate\n"
   ";; exceptions.  One s-expression: an envelope with a version, a digest of\n"
   ";; the privacy datum's text, and the datum.  A reader refuses a digest that\n"
   ";; does not match.\n"
   ";;\n"
   ";; Written by anansi when a decision changes; read when a command first\n"
   ";; needs a decision.\n"))

(define (privacy-file-text store)
  "Return @var{store} as the complete text of a privacy file."
  (string-append %header
                 "\n"
                 (with-output-to-string
                   (lambda () (write (privacy-file-datum store))))
                 "\n"))

(define (write-privacy-file! path store)
  "Write @var{store} to @var{path} atomically and return @var{path}.

The file is mode 0600: it says which sites a person trusted and which
certificates they accepted, and another user has no business reading it.
"
  (unless (string? path)
    (refuse 'write-privacy-file! "a privacy file name is a string, not ~s" path))
  (write-atomic-file! path (privacy-file-text store)))

;; ====== Reading the file ======

;; One clause of a datum: `(name value)`.  Every list this reader meets is
;; checked at each level, because a privacy file is a person's disk and an error
;; three frames down is not the sentence they can act on.
(define (one-value procedure name datum)
  (unless (and (list? datum)
            (eq? (car datum) name)
            (pair? (cdr datum))
            (null? (cddr datum)))
    (refuse procedure "expected (~a VALUE), not ~s" name datum))
  (cadr datum))

(define (find-clause procedure clauses name)
  (let ((clause (assoc name clauses)))
    (unless clause
      (refuse procedure "the privacy file names no (~a ...)" name))
    clause))

(define (datum->permission procedure datum)
  (unless (and (list? datum) (eq? (car datum) 'permission))
    (refuse procedure "a permission in the file starts with permission, not ~s" datum))
  (let* ((clauses (cdr datum))
         (origin (one-value procedure 'origin (find-clause procedure clauses 'origin)))
         (kind (one-value procedure 'kind (find-clause procedure clauses 'kind)))
         (verdict (one-value procedure 'verdict (find-clause procedure clauses 'verdict)))
         (duration (one-value procedure 'duration (find-clause procedure clauses 'duration))))
    (%make-permission (require-origin procedure origin)
                      (require-permission-kind procedure kind)
                      (require-verdict procedure verdict)
                      (require-duration procedure duration))))

(define (datum->certificate procedure datum)
  (unless (and (list? datum) (eq? (car datum) 'certificate))
    (refuse procedure "a certificate in the file starts with certificate, not ~s" datum))
  (let* ((clauses (cdr datum))
         (origin (one-value procedure 'origin (find-clause procedure clauses 'origin)))
         (expires-at (one-value procedure 'expires-at
                                (find-clause procedure clauses 'expires-at))))
    (%make-certificate-exception
     (require-https-origin procedure origin)
     (if (and (integer? expires-at) (> expires-at 0))
       expires-at
       (refuse procedure
               "a certificate exception expires at a positive whole number of seconds, not ~s"
               expires-at)))))

(define (datum->store procedure datum)
  (unless (list? datum)
    (refuse procedure "a privacy datum is a list, not ~s" datum))
  (let* ((clauses datum)
         (permissions (one-value procedure 'permissions
                                 (find-clause procedure clauses 'permissions)))
         (certificates (one-value procedure 'certificates
                                  (find-clause procedure clauses 'certificates))))
    (unless (and (list? permissions) (every (lambda (entry)
                                              (and (list? entry) (eq? (car entry) 'permission)))
                                            permissions))
      (refuse procedure "the permissions in the file are a list of permissions, not ~s"
              permissions))
    (unless (and (list? certificates)
              (every (lambda (entry)
                       (and (list? entry)
                         (eq? (car entry) 'certificate)))
                     certificates))
      (refuse procedure "the certificates in the file are a list of certificates, not ~s"
              certificates))
    (let ((store (make-privacy-store)))
      (for-each
       (lambda (entry)
         (let ((permission (datum->permission procedure entry)))
           (hash-set! (%privacy-permissions store)
                      (permission-key (permission-origin permission)
                                      (permission-kind permission))
                      permission)))
       permissions)
      (for-each
       (lambda (entry)
         (let ((exception (datum->certificate procedure entry)))
           (hash-set! (%privacy-certificates store)
                      (certificate-exception-origin exception)
                      exception)))
       certificates)
      store)))

(define (file-datum->store datum)
  "Return the privacy store the file envelope @var{datum} holds.

The kind, the version, the digest, the privacy datum and its entries are checked
in the order a reader meets them.  The digest is checked against the exact text
the datum writes, so a hand-edited file is refused instead of loaded.
"
  (unless (and (list? datum) (pair? datum) (eq? (car datum) 'anansi-privacy-file))
    (refuse 'file-datum->store
            "a privacy file starts with anansi-privacy-file, not ~s"
            datum))
  (let ((clauses (cdr datum)))
    (unless (list? clauses)
      (refuse 'file-datum->store "a privacy file is a proper list, not ~s" datum))
    (let ((version (one-value 'file-datum->store 'version
                              (find-clause 'file-datum->store clauses 'version)))
          (digest (one-value 'file-datum->store 'digest
                             (find-clause 'file-datum->store clauses 'digest)))
          (privacy (one-value 'file-datum->store 'privacy
                              (find-clause 'file-datum->store clauses 'privacy))))
      (unless (eqv? version %file-version)
        (refuse 'file-datum->store
                "this build reads privacy file version ~a, and the file says ~s"
                %file-version version))
      (unless (and (string? digest)
                (string-prefix? "sha256:" digest)
                (= (string-length digest) (+ 7 64)))
        (refuse 'file-datum->store
                "a privacy file's digest is \"sha256:\" and 64 hex digits, not ~s"
                digest))
      (let ((expected (sha256-file-digest (privacy-datum-text privacy))))
        (unless (equal? digest expected)
          (refuse 'file-datum->store
                  (string-append
                   "the privacy file's digest does not match its text: "
                   "the envelope says ~a and the datum is ~a")
                  digest
                  expected)))
      (datum->store 'file-datum->store privacy))))

;; One datum from PORT, refused with PATH in the sentence.  The helper keeps the
;; reader's nested catches at two indentation levels instead of six.
(define (read-privacy-datum port path)
  (catch 'read-error
         (lambda () (read port))
         (lambda (key . arguments)
           (refuse 'read-privacy-file
                   "~a does not hold a readable s-expression: ~a"
                   path
                   (system-sentence arguments "the reader refused it")))))

(define (read-privacy-file path)
  "Return the privacy store in the file at @var{path}.

The file must hold exactly one datum and nothing but whitespace after it.  A
missing file, a torn digest, an unknown version and a malformed entry are
refused by name.  `load-privacy-file' is the tolerant reader a browser starts
with.
"
  (unless (string? path)
    (refuse 'read-privacy-file "a file name is a string, not ~s" path))
  (catch 'system-error
         (lambda ()
           (call-with-input-file path
                                 (lambda (port)
                                   (set-port-encoding! port "UTF-8")
                                   (let ((datum (read-privacy-datum port path)))
                                     (when (eof-object? datum)
                                       (refuse 'read-privacy-file "~a is empty" path))
                                     (let ((extra (read-privacy-datum port path)))
                                       (unless (eof-object? extra)
                                         (refuse 'read-privacy-file
                                                 "~a holds a second datum: ~s"
                                                 path
                                                 extra)))
                                     (file-datum->store datum)))))
         (lambda (key . arguments)
           (refuse 'read-privacy-file
                   "~a cannot be read: ~a"
                   path
                   (system-sentence arguments "the operating system refused it")))))

(define* (load-privacy-file path #:key (on-torn (lambda (message) #t)))
  "Return the privacy store in @var{path}, or an empty store when it cannot be read.

A missing file is the first run of a browser and is not an error.  A file this
build cannot read is ignored rather than loaded: the answer is an empty store and
@var{on-torn} receives one sentence saying why.  The bad file is left untouched.
"
  (cond
    [(not (and (string? path) (file-exists? path))) (make-privacy-store)]
    [else
      (catch 'privacy-error
             (lambda () (read-privacy-file path))
             (lambda (key procedure message arguments data)
               (on-torn (apply format #f message arguments))
               (make-privacy-store)))]))

;; ====== Where it lives ======

(define (default-privacy-file)
  "Return the privacy file a run uses when nothing names another, or @code{#f}.

The rule is the XDG one, because the file is state:
@code{$XDG_STATE_HOME/anansi/privacy.scm}, or
@code{$HOME/.local/state/anansi/privacy.scm} when that variable is unset.  A
machine with neither variable answers @code{#f}, and the caller decides whether
that is a run without persistence or a refusal.
"
  (let ((state (getenv "XDG_STATE_HOME"))
        (home (getenv "HOME")))
    (cond
      [(and state (not (string-null? state)))
       (string-append state "/anansi/privacy.scm")]
      [(and home (not (string-null? home)))
       (string-append home "/.local/state/anansi/privacy.scm")]
      [else #f])))
