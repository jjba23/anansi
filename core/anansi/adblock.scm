;; anansi -- the ad-block filter-list compiler
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Ad blocking as data, compiled by the core (issue #54, ADR-103).
;;
;; An ad blocker is only as durable as its input format and the place it runs.
;; This module reads the community's standard filter-list syntax -- Adblock Plus
;; and EasyList network and element-hiding rules, hosts-file lines and bare
;; hostnames -- and compiles what the policy bundle can enforce into the host's
;; engine-neutral rules: host-pattern `block' rules and a page-wide CSS sheet
;; that hides the selectors a list names.  Nothing here talks to an engine,
;; opens a file or runs on a request: the output is data the existing bundle
;; already carries, so every engine that implements the contract gets the same
;; blocking and a future engine needs no extension API.
;;
;; *An honest subset.*  The request contract matches a URL by host, not by path,
;; resource type or initiator, so a rule that names a path, an option such as
;; `$third-party', a wildcard or a regular expression cannot be applied
;; faithfully.  The compiler does not widen such a rule into a host block; it
;; counts every rule it leaves out under a named reason (`adblock-skipped'), and
;; the mode's prompt shows the counts.  When the contract grows a matcher for one
;; of those dimensions, the compiler emits it and the count falls without
;; changing the list format or the mode.
;;
;; *Exceptions.*  The bundle has no allow action, so an exception is resolved
;; here, at compile time: an allowed host drops every block host whose pattern
;; overlaps it (equal, parent or subdomain), because a host-only block rule
;; cannot carve a hole in a broader one.  Overlap fails open: an exception wins.
;; A rule that merely adds a redundant subdomain of an already blocked host
;; collapses into its parent.

(define-module (anansi adblock)
  #:declarative? #t
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:export (adblock-compile
            adblock-compilation?
            adblock-block-hosts
            adblock-allow-hosts
            adblock-hide-selectors
            adblock-skipped
            adblock-intercept-rules
            adblock-content-rules))

;; The reasons a filter-list line can be left out, in the order the report
;; shows them.  Every skip is one of these: a rule that cannot be enforced is
;; counted by name rather than silently rewritten into a broader one.
(define %skip-reasons
  '(option
    path
    pattern
    cosmetic-scoped
    cosmetic-exception
    cosmetic-extended
    scriptlet
    invalid))

;; Hostnames a hosts file uses for the machine itself.  They are never turned
;; into block rules: a hosts file that starts with its `localhost' header must
;; not make the browser refuse the local machine.
(define %reserved-hosts
  '("localhost"
    "localhost.localdomain"
    "local"
    "broadcasthost"
    "ip6-localhost"
    "ip6-loopback"
    "ip6-localnet"
    "ip6-mcastprefix"
    "ip6-allnodes"
    "ip6-allrouters"
    "ip6-allhosts"
    "localhost4"
    "localhost4.localdomain4"
    "localhost6"
    "localhost6.localdomain6"))

;; The ASCII characters a hostname label may contain, after lower-casing.
(define %host-characters
  (string->char-set "abcdefghijklmnopqrstuvwxyz0123456789-"))

;; A `<adblock-compilation>' is the compiler's whole answer: the effective host
;; patterns, the exceptions that removed others, the generic CSS selectors and
;; the counts of rules the contract cannot enforce.
(define-record-type <adblock-compilation>
  (%make-adblock-compilation block-hosts allow-hosts hide-selectors skipped)
  %adblock-compilation?
  (block-hosts %adblock-block-hosts)
  (allow-hosts %adblock-allow-hosts)
  (hide-selectors %adblock-hide-selectors)
  (skipped %adblock-skipped))

(define (adblock-compilation? value)
  "Return @code{#t} when @var{value} is a compiled adblock rule set."
  (%adblock-compilation? value))

;; The argument check every public reader shares: a record error three frames
;; down is not the sentence for a value that is not a compilation.
(define (check-compilation procedure compilation)
  (unless (adblock-compilation? compilation)
    (error "~a wants a compiled adblock rule set, not ~s"
           procedure compilation)))

(define (adblock-block-hosts compilation)
  "Return the effective host patterns @var{compilation} compiles to block rules.

The list is sorted, duplicate-free, lower-cased, and has lost every host an
exception overlaps and every subdomain a broader block already covers."
  (check-compilation 'adblock-block-hosts compilation)
  (%adblock-block-hosts compilation))

(define (adblock-allow-hosts compilation)
  "Return the allowed host patterns @var{compilation} compiled from its lists.

The list is sorted and duplicate-free; its entries are the `@@||host^' rules
plus the `adblock-allow' patterns the caller passed to @code{adblock-compile}."
  (check-compilation 'adblock-allow-hosts compilation)
  (%adblock-allow-hosts compilation))

(define (adblock-hide-selectors compilation)
  "Return the generic CSS selectors @var{compilation} compiles to hide.

The list is sorted and duplicate-free.  Each selector came from a `##selector'
element-hiding rule; site-scoped rules are not here because the content
contract applies a sheet to every page, not to one site."
  (check-compilation 'adblock-hide-selectors compilation)
  (%adblock-hide-selectors compilation))

(define (adblock-skipped compilation)
  "Return the rules @var{compilation} could not enforce, as a `(reason . count)' alist.

The reasons are the symbols @code{option}, @code{path}, @code{pattern},
@code{cosmetic-scoped}, @code{cosmetic-exception}, @code{cosmetic-extended},
@code{scriptlet} and @code{invalid}; a reason with no rules is omitted.  The
alist is in that fixed order, so two compiles of the same lists compare equal."
  (check-compilation 'adblock-skipped compilation)
  (%adblock-skipped compilation))

;; A host is a lower-case ASCII hostname: dot-separated labels of letters,
;; digits and internal hyphens, ending without a dot.  A trailing dot in the
;; source (an FQDN) is dropped before the check.
(define (valid-host-label? label)
  (and (> (string-length label) 0)
    (<= (string-length label) 63)
    (not (char=? (string-ref label 0) #\-))
    (not (char=? (string-ref label (1- (string-length label))) #\-))
    (string-every (lambda (character)
                    (char-set-contains? %host-characters character))
                  label)))

(define (normalize-host text)
  "Return TEXT as a lower-case hostname, or @code{#f} when it is not one."
  (and (string? text)
    (let* ((trimmed (string-trim-both text))
           (lowered (string-downcase trimmed))
           (host (if (string-suffix? "." lowered)
                   (substring lowered 0 (- (string-length lowered) 1))
                   lowered)))
      (and (> (string-length host) 0)
        (<= (string-length host) 253)
        (not (string-prefix? "." host))
        (every valid-host-label? (string-split host #\.))
        host))))

;; HOST and each parent suffix, most specific first:
;; `("ads.example.com" "example.com" "com")'.
(define (host-parents host)
  (let loop ((current host) (parents (list host)))
    (let ((dot (string-index current #\.)))
      (if dot
        (let ((parent (substring current (1+ dot))))
          (loop parent (cons parent parents)))
        (reverse parents)))))

;; A hosts-file address: the IP column the hosts format puts before a hostname.
;; Only the forms a hosts file uses are accepted, so a bare hostname is never
;; mistaken for an address.
(define (hosts-address? token)
  (or (string=? token "::")
    (string=? token "::1")
    (let ((parts (string-split token #\.)))
      (and (>= (length parts) 4)
        (every (lambda (part)
                 (and (> (string-length part) 0)
                   (string-every char-numeric? part)))
               parts)))))

(define (valid-selector? selector)
  (and (not (string-null? selector))
    (not (string-contains selector "{"))
    (not (string-contains selector "}"))
    (not (string-contains selector "\n"))
    (not (string-contains selector "\r"))))

(define (without-comment line)
  (let ((hash (string-index line #\#)))
    (if hash (substring line 0 hash) line)))

;; One network rule on LINE, or a skip under a named reason.  Only an anchored
;; host rule with no options and no path can be expressed as a host pattern.
(define (parse-network-line! line add-block! add-allow! skip!)
  (let* ((exception? (string-prefix? "@@" line))
         (rule (if exception? (substring line 2) line))
         (after-anchor (if (string-prefix? "||" rule)
                         (substring rule 2)
                         #f)))
    (cond
      [(not after-anchor) (skip! 'pattern)]
      [(string-index after-anchor #\$) (skip! 'option)]
      [(string-index after-anchor #\/) (skip! 'path)]
      [(not (string-suffix? "^" after-anchor)) (skip! 'pattern)]
      [else
        (let* ((host (normalize-host
                      (substring after-anchor 0
                                 (- (string-length after-anchor) 1)))))
          (cond
            [(not host) (skip! 'pattern)]
            [(member host %reserved-hosts) #t]
            [else ((if exception? add-allow! add-block!) host)]))])))

(define* (adblock-compile texts #:key (allow '()))
  "Compile filter-list @var{texts} into one engine-neutral rule set.

@var{texts} is a list of strings in Adblock Plus (EasyList) syntax, hosts-file
syntax, or bare hostnames per line.  The compiler keeps only the rules the
policy bundle can enforce without guessing: host-anchored block rules
(@code{||host^}), host-level exceptions (@code{@@||host^}), hosts-file entries,
bare hostnames, and generic element-hiding rules (@code{##selector}).
Exceptions -- including the host patterns in @var{allow}, such as the
@code{adblock-allow} row -- win over every block rule whose host pattern
overlaps them (equal, parent or subdomain), because a host-only block rule
cannot carve a hole in a broader one.

Rules this compiler cannot apply faithfully are counted by reason in
@code{adblock-skipped} instead of being widened: @code{option} (a rule with
@code{$options}), @code{path} (a URL path), @code{pattern} (another network
pattern, wildcard or regular expression), @code{cosmetic-scoped} (a site-only
element-hiding rule), @code{cosmetic-exception}, @code{cosmetic-extended},
@code{scriptlet}, and @code{invalid} (a malformed hosts entry or selector).

@example
(adblock-compile (list \"||ads.example.com^\\n##.ad-banner\\n\"))
@end example"
  (unless (list? texts)
    (error "adblock-compile wants a list of filter-list texts, not ~s" texts))
  (unless (list? allow)
    (error "adblock-compile wants a list of allowed host patterns, not ~s"
           allow))
  (let ((block-table (make-hash-table))
        (allow-table (make-hash-table))
        (selector-table (make-hash-table))
        (skip-table (make-hash-table)))

    (define (add-block! host) (hash-set! block-table host #t))
    (define (add-allow! host) (hash-set! allow-table host #t))
    (define (add-selector! selector) (hash-set! selector-table selector #t))
    (define (skip! reason)
      (hash-set! skip-table reason (1+ (or (hash-ref skip-table reason) 0))))

    (define (parse-host-token! token)
      (let ((host (normalize-host token)))
        (cond
          [(not host) (skip! 'invalid)]
          [(member host %reserved-hosts) #t]
          [else (add-block! host)])))

    (define (parse-other-line! line)
      (let* ((uncommented (string-trim-both (without-comment line)))
             (tokens (string-tokenize uncommented)))
        (cond
          [(null? tokens) #t]
          [(hosts-address? (car tokens))
           (for-each parse-host-token! (cdr tokens))]
          [(and (null? (cdr tokens)) (normalize-host (car tokens)))
           (let ((host (normalize-host (car tokens))))
             (unless (member host %reserved-hosts)
               (add-block! host)))]
          [(or (string-prefix? "@@" uncommented)
             (string-prefix? "||" uncommented))
           (parse-network-line! uncommented add-block! add-allow! skip!)]
          [else (skip! 'pattern)])))

    (define (parse-line! raw-line)
      (let ((line (string-trim-both raw-line)))
        (cond
          [(string-null? line) #t]
          [(string-prefix? "!" line) #t]
          [(and (string-prefix? "[" line) (string-suffix? "]" line)) #t]
          [(string-contains line "#@#") (skip! 'cosmetic-exception)]
          [(or (string-contains line "#?#")
             (string-contains line "#$#")
             (string-contains line "#%#"))
           (skip! 'cosmetic-extended)]
          [(or (string-contains line "##+js(")
             (string-contains line "#@+js("))
           (skip! 'scriptlet)]
          [(string-prefix? "##" line)
           (let ((selector (string-trim-both (substring line 2))))
             (if (valid-selector? selector)
               (add-selector! selector)
               (skip! 'invalid)))]
          [(string-contains line "##") (skip! 'cosmetic-scoped)]
          [(string-prefix? "#" line) #t]
          [else (parse-other-line! line)])))

    (for-each
     (lambda (text)
       (unless (string? text)
         (error "adblock-compile wants filter-list text strings, not ~s" text))
       (for-each parse-line! (string-split text #\newline)))
     texts)

    (for-each
     (lambda (entry)
       (let ((host (and (string? entry) (normalize-host entry))))
         (cond
           [(not host) (skip! 'invalid)]
           [(member host %reserved-hosts) #t]
           [else (hash-set! allow-table host #t)])))
     allow)

    (let* ((allow-hosts
            (sort (hash-map->list (lambda (key value) key) allow-table)
                  string<?))
           (allow-set (make-hash-table))
           (allow-ancestors (make-hash-table)))
      (for-each (lambda (host)
                  (hash-set! allow-set host #t)
                  (for-each (lambda (ancestor)
                              (hash-set! allow-ancestors ancestor #t))
                            (host-parents host)))
                allow-hosts)

      ;; A block host is dropped when its pattern and some allowed host's
      ;; pattern would both match one request: the host itself or a parent is
      ;; allowed, or the host is an allowed host's parent.
      (define (overlaps-allow? host)
        (or (hash-ref allow-ancestors host)
          (any (lambda (candidate) (hash-ref allow-set candidate))
               (host-parents host))))

      (let ((surviving (make-hash-table)))
        (for-each (lambda (host)
                    (unless (overlaps-allow? host)
                      (hash-set! surviving host #t)))
                  (sort (hash-map->list (lambda (key value) key) block-table)
                        string<?))
        (let* ((redundant?
                (lambda (host)
                  (any (lambda (parent)
                         (and (not (string=? parent host))
                           (hash-ref surviving parent)))
                       (host-parents host))))
               (block-hosts
                (filter (lambda (host) (not (redundant? host)))
                        (sort (hash-map->list (lambda (key value) key) surviving)
                              string<?)))
               (hide-selectors
                (sort (hash-map->list (lambda (key value) key) selector-table)
                      string<?))
               (skipped
                (filter-map (lambda (reason)
                              (let ((count (hash-ref skip-table reason)))
                                (and count (> count 0) (cons reason count))))
                            %skip-reasons)))
          (%make-adblock-compilation block-hosts allow-hosts
                                     hide-selectors skipped))))))

(define (adblock-intercept-rules compilation)
  "Return the intercept rules @var{compilation} contributes: one @code{block} per host.

Each rule is the policy bundle's mode-rule shape, an alist of string keys
@code{action} and @code{pattern}, ready for a mode's @code{#:intercept}
producer."
  (check-compilation 'adblock-intercept-rules compilation)
  (map (lambda (host)
         (list (cons "action" "block") (cons "pattern" host)))
       (%adblock-block-hosts compilation)))

(define (adblock-content-rules compilation)
  "Return the content rules @var{compilation} contributes: one CSS sheet, or none.

The sheet has one @code{display: none !important} rule per generic selector, so
one selector the engine cannot parse does not take the others down with it.
When the compilation has no selectors the answer is the empty list, because a
mode with no element-hiding rules must add no empty sheet."
  (check-compilation 'adblock-content-rules compilation)
  (let ((selectors (%adblock-hide-selectors compilation)))
    (if (null? selectors)
      '()
      (list
       (list (cons "kind" "css")
             (cons "text"
                   (string-concatenate
                    (map (lambda (selector)
                           (string-append
                            selector " { display: none !important; }\n"))
                         selectors))))))))
