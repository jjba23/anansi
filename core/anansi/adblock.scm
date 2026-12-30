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
;; engine-neutral rules: host-pattern `block' and `allow' rules with optional
;; path, page-domain, party and resource-type matchers, and scoped CSS sheets
;; that hide the selectors a list names on the sites it names.  Nothing here
;; talks to an engine, opens a file or runs on a request: the output is data the
;; existing bundle already carries, so every engine that implements the contract
;; gets the same blocking and a future engine needs no extension API.
;;
;; *An honest subset.*  The contract matches a host, a literal URL path-prefix,
;; the top document's domain, first- or third-party and a closed set of resource
;; types.  A rule that needs a wildcard, a regular expression, a negated resource
;; type, another option or a mixed `$domain=include|~exclude' list cannot be
;; applied faithfully; the compiler does not widen it.  It counts every rule it
;; leaves out under a named reason (`adblock-skipped'), and the mode's prompt
;; shows the counts.  When the contract grows a matcher for one of those
;; dimensions, the compiler emits it and the count falls without changing the
;; list format or the mode.
;;
;; *Exceptions.*  An exception is an `allow' rule in the bundle, so it carves a
;; hole in a broader block instead of dropping the block at compile time.  An
;; allow rule wins over any matching block rule.  The compiler only collapses a
;; block rule whose host (or a parent host) has a broader host-only block rule:
;; that broader rule already matches every request the scoped rule matches.
;;
;; *Scoped hiding.*  A selector's hide and exception domains are resolved here
;; into disjoint site scopes: each content rule carries the domains it applies
;; to (`sites') and the domains it excludes (`exclude-sites'), and the host adds
;; a guard on the page hostname before it applies the sheet or script.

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

;; The resource types the policy contract can carry and the WebKit and Chromium
;; adapters both recognise, in the order the compiler writes them.
(define %resource-types
  '("script" "image" "stylesheet" "font" "media"
    "subdocument" "xmlhttprequest" "ping"))

;; A network rule after parsing: its action, host pattern and optional matchers.
;; A host-only rule has no path, no domains, no party and no types.
(define-record-type <network-rule>
  (%make-network-rule action host path domains exclude-domains party types)
  network-rule?
  (action network-rule-action)
  (host network-rule-host)
  (path network-rule-path)
  (domains network-rule-domains)
  (exclude-domains network-rule-exclude-domains)
  (party network-rule-party)
  (types network-rule-types))

;; A `<adblock-compilation>' is the compiler's whole answer: the effective
;; network rules, the selectors hidden somewhere and their site scopes, and the
;; counts of rules the contract cannot enforce.
(define-record-type <adblock-compilation>
  (%make-adblock-compilation block-rules allow-rules hide-selectors scopes skipped)
  %adblock-compilation?
  (block-rules %adblock-block-rules)
  (allow-rules %adblock-allow-rules)
  (hide-selectors %adblock-hide-selectors)
  (scopes %adblock-scopes)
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
  "Return the host patterns of @var{compilation}'s block rules.

The list is sorted, duplicate-free and lower-cased; a host with two block rules
that differ only in their path or options is named once.  A block rule that is a
subdomain of a broader host-only block rule is collapsed into its parent."
  (check-compilation 'adblock-block-hosts compilation)
  (sort (delete-duplicates
         (map network-rule-host (%adblock-block-rules compilation)) string=?)
        string<?))

(define (adblock-allow-hosts compilation)
  "Return the host-only patterns @var{compilation} allows.

The list is sorted and duplicate-free; its entries are the host-only
@code{@@||host^} rules plus the @code{adblock-allow} patterns the caller passed
to @code{adblock-compile}.  Path- or option-scoped allow rules are not here:
their full shape is in @code{adblock-intercept-rules}."
  (check-compilation 'adblock-allow-hosts compilation)
  (sort (delete-duplicates
         (filter-map (lambda (rule)
                       (and (host-only-rule? rule) (network-rule-host rule)))
                     (%adblock-allow-rules compilation))
               string=?)
        string<?))

(define (adblock-hide-selectors compilation)
  "Return every CSS selector @var{compilation} hides somewhere.

The list is sorted and duplicate-free.  A selector came from a generic
@code{##selector} rule or a site-scoped rule; a selector an exception removes on
every site is not here.  Each selector's sites are in the content rules."
  (check-compilation 'adblock-hide-selectors compilation)
  (%adblock-hide-selectors compilation))

(define (adblock-skipped compilation)
  "Return the rules @var{compilation} could not enforce, as a `(reason . count)' alist.

The reasons are the symbols @code{option}, @code{path}, @code{pattern},
@code{cosmetic-extended}, @code{scriptlet} and @code{invalid}; a reason with no
rules is omitted.  The alist is in that fixed order, so two compiles of the same
lists compare equal."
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

;; A literal URL path prefix the contract can match: starts with `/', is
;; printable ASCII and carries no wildcard, separator, alternation or fragment.
(define (valid-path-prefix? path)
  (and (string-prefix? "/" path)
    (string-every (lambda (character)
                    (let ((code (char->integer character)))
                      (and (>= code 33)
                        (<= code 126)
                        (not (memv character '(#\* #\^ #\| #\#))))))
                  path)))

;; Split a `$domain=' value into `(includes excludes)', or @code{#f} when an
;; entry is not a hostname.  A leading `~' marks an excluded page domain.
(define (parse-domain-list value)
  (let loop ((tokens (string-split value #\|)) (includes '()) (excludes '()))
    (if (null? tokens)
      (cons (sort (delete-duplicates includes string=?) string<?)
            (sort (delete-duplicates excludes string=?) string<?))
      (let* ((token (string-trim-both (car tokens)))
             (negative? (string-prefix? "~" token))
             (text (if negative? (substring token 1) token))
             (host (normalize-host text)))
        (if (not host)
          #f
          (if negative?
            (loop (cdr tokens) includes (cons host excludes))
            (loop (cdr tokens) (cons host includes) excludes)))))))

;; Whether an excluded page domain lies inside an included domain's subtree:
;; the include then matches hosts the exclusion must remove.
(define (exclude-inside-include? included excluded)
  (or (string=? included excluded)
    (string-suffix? (string-append "." included) excluded)))

;; Parse `$options' into `(party domains exclude-domains types)', or #f when
;; an option is one the contract cannot apply faithfully.  A mixed
;; `$domain=include|~exclude' list with an exclusion inside an include is
;; refused rather than widened; an exclusion disjoint from every include is a
;; no-op and is dropped.
(define (parse-options option-text)
  (let ((tokens (string-split option-text #\,)))
    (let loop ((rest tokens) (party #f) (domains '()) (excludes '()) (types '()))
      (if (null? rest)
        (let* ((active-excludes
                (filter (lambda (excluded)
                          (any (lambda (included)
                                 (exclude-inside-include? included excluded))
                               domains))
                        excludes)))
          (cond
            [(and (pair? domains) (pair? active-excludes)) #f]
            [(null? domains)
             (list party '() excludes
                   (filter (lambda (type) (member type types))
                           %resource-types))]
            [else
             (list party domains '()
                   (filter (lambda (type) (member type types))
                           %resource-types))]))
        (let* ((token (string-trim-both (car rest)))
               (lowered (string-downcase token)))
          (cond
            [(string-null? token) #f]
            [(or (string=? lowered "third-party") (string=? lowered "3p"))
             (if (and party (not (eq? party 'third-party)))
               #f
               (loop (cdr rest) 'third-party domains excludes types))]
            [(or (string=? lowered "first-party")
                 (string=? lowered "1p")
                 (string=? lowered "~third-party"))
             (if (and party (not (eq? party 'first-party)))
               #f
               (loop (cdr rest) 'first-party domains excludes types))]
            [(string-prefix? "domain=" lowered)
             (let ((parsed (parse-domain-list
                            (substring token (string-length "domain=")))))
               (if (not parsed)
                 #f
                 (loop (cdr rest) party
                       (append domains (car parsed))
                       (append excludes (cdr parsed))
                       types)))]
            [(member lowered %resource-types)
             (loop (cdr rest) party domains excludes
                   (cons lowered types))]
            [else #f]))))))

;; One network rule on LINE as a `<network-rule>', or a skip under a named
;; reason.  `@@' makes an allow rule; `||host^', `||host/path' and `||host'
;; are the anchored forms the compiler understands.
(define (parse-network-line! line skip!)
  (let* ((exception? (string-prefix? "@@" line))
         (action (if exception? 'allow 'block))
         (rule (if exception? (substring line 2) line))
         (after-anchor (and (string-prefix? "||" rule)
                            (substring rule 2))))
    (if (not after-anchor)
      (begin (skip! 'pattern) #f)
      (let* ((dollar (string-index after-anchor #\$))
             (pattern-part (if dollar
                             (substring after-anchor 0 dollar)
                             after-anchor))
             (options (if dollar
                        (parse-options (substring after-anchor (1+ dollar)))
                        (list #f '() '() '())))
             (slash (string-index pattern-part #\/)))
        (cond
          ((not options) (skip! 'option) #f)
          ((and slash
                (string-index (substring pattern-part 0 slash) #\^))
           (skip! 'pattern) #f)
          (else
           (let* ((raw-host (if slash
                              (substring pattern-part 0 slash)
                              pattern-part))
                  (raw-path (and slash (substring pattern-part slash)))
                  (host-text (if (and (not slash)
                                      (string-suffix? "^" raw-host))
                               (substring raw-host 0
                                          (- (string-length raw-host) 1))
                               raw-host))
                  (host (normalize-host host-text)))
             (cond
               ((not host) (skip! 'pattern) #f)
               ((and raw-path (not (valid-path-prefix? raw-path)))
                (skip! 'path) #f)
               ((member host %reserved-hosts) #f)
               (else
                (let* ((path (and raw-path
                                  (not (string=? raw-path "/"))
                                  raw-path))
                       (party (car options))
                       (domains (cadr options))
                       (excludes (caddr options))
                       (types (cadddr options)))
                  (%make-network-rule action host path domains excludes
                                      party types)))))))))))

;; Whether RULE matches every request on its host: no matcher beyond `host'.
(define (host-only-rule? rule)
  (and (not (network-rule-path rule))
    (null? (network-rule-domains rule))
    (null? (network-rule-exclude-domains rule))
    (not (network-rule-party rule))
    (null? (network-rule-types rule))))

;; A deterministic string key for one network rule, used for dedupe and sort.
(define (network-rule-key rule)
  (string-join
   (list (symbol->string (network-rule-action rule))
         (network-rule-host rule)
         (or (network-rule-path rule) "")
         (string-join (network-rule-domains rule) ",")
         (string-join (network-rule-exclude-domains rule) ",")
         (if (network-rule-party rule)
           (symbol->string (network-rule-party rule))
           "")
         (string-join (network-rule-types rule) ","))
   "\n"))

;; Parse a cosmetic line's domain list into `(includes . excludes)', or #f when
;; an entry is not a hostname.  An empty domain list is generic: no includes and
;; no excludes.
(define (parse-cosmetic-domains text)
  (if (string-null? text)
    (cons '() '())
    (let loop ((tokens (string-split text #\,)) (includes '()) (excludes '()))
      (if (null? tokens)
        (cons (sort (delete-duplicates includes string=?) string<?)
              (sort (delete-duplicates excludes string=?) string<?))
        (let* ((token (string-trim-both (car tokens)))
               (negative? (string-prefix? "~" token))
               (raw (if negative? (substring token 1) token))
               (host (normalize-host raw)))
          (if (not host)
            #f
            (if negative?
              (loop (cdr tokens) includes (cons host excludes))
              (loop (cdr tokens) (cons host includes) excludes))))))))

;; Whether a mentioned domain D is active for a scope at a host whose matching
;; mentioned domains are ANCESTORS: an include matches when it is one of those
;; suffixes; an exclude removes the host when it is one of them.
(define (scope-active? scope ancestors)
  (let ((includes (car scope))
        (excludes (cdr scope)))
    (and (or (null? includes)
             (any (lambda (domain) (member domain ancestors)) includes))
      (not (any (lambda (domain) (member domain ancestors)) excludes)))))

(define (make-domain-trie mentioned)
  "Return `(children . ancestors)' tables for the sorted domain set MENTIONED.

CHILDREN maps a node (`#f' for the root, or a domain string) to its immediate
mentioned child domains, sorted.  ANCESTORS maps each node to the mentioned
domains whose subtree contains it."
  (let ((mentioned-set (make-hash-table))
        (children (make-hash-table))
        (ancestors (make-hash-table)))
    (for-each (lambda (domain) (hash-set! mentioned-set domain #t)) mentioned)
    (hash-set! children #f '())
    (for-each
     (lambda (domain)
       (let loop ((parents (cdr (host-parents domain))))
         (if (null? parents)
           (let ((top (or (hash-ref children #f) '())))
             (hash-set! children #f (cons domain top)))
           (let ((parent (car parents)))
             (if (hash-ref mentioned-set parent)
               (let ((siblings (or (hash-ref children parent) '())))
                 (hash-set! children parent (cons domain siblings)))
               (loop (cdr parents)))))))
     mentioned)
    (for-each
     (lambda (domain)
       (let ((matching
              (filter (lambda (candidate)
                        (or (string=? candidate domain)
                          (string-suffix? (string-append "." candidate) domain)))
                      mentioned)))
         (hash-set! ancestors domain (sort matching string<?))))
     mentioned)
    (hash-set! ancestors #f '())
    (for-each
     (lambda (node)
       (hash-set! children node
                  (sort (or (hash-ref children node) '()) string<?)))
     (cons #f mentioned))
    (cons children ancestors)))

;; The effective scopes for one selector: a list of `(includes . excludes)'
;; rules whose union is exactly the hosts where a hide rule applies and no
;; exception rule does.  A selector hidden nowhere answers the empty list.
(define (effective-selector-scopes hide-scopes exception-scopes)
  (let* ((mentioned
          (sort (delete-duplicates
                 (append-map (lambda (scope)
                               (append (car scope) (cdr scope)))
                             (append hide-scopes exception-scopes))
                 string=?)
                string<?))
         (tables (make-domain-trie mentioned))
         (children (car tables))
         (ancestors (cdr tables))
         (nodes (cons #f mentioned))
         (hidden (make-hash-table)))
    (for-each
     (lambda (node)
       (let ((node-ancestors (hash-ref ancestors node)))
         (hash-set! hidden node
                    (and (any (lambda (scope)
                                (scope-active? scope node-ancestors))
                              hide-scopes)
                      (not (any (lambda (scope)
                                  (scope-active? scope node-ancestors))
                                exception-scopes))))))
     nodes)
    (define (all-hidden? node)
      (and (hash-ref hidden node)
        (every all-hidden? (or (hash-ref children node) '()))))
    (define (any-hidden? node)
      (or (hash-ref hidden node)
        (any any-hidden? (or (hash-ref children node) '()))))
    (define (rules node)
      (let ((kids (or (hash-ref children node) '())))
        (cond
          [(hash-ref hidden node)
           (if (every all-hidden? kids)
             (list (cons (if node (list node) '()) '()))
             (let ((partial (filter any-hidden? kids))
                   (excluded (remove all-hidden? kids)))
               (append
                (list (cons (if node (list node) '()) excluded))
                (append-map rules partial))))]
          [else (append-map rules (filter any-hidden? kids))])))
    (sort (delete-duplicates (rules #f))
          (lambda (left right)
            (string<? (scope-key left) (scope-key right))))))

;; A deterministic key for one selector scope rule.
(define (scope-key scope)
  (string-append (string-join (car scope) ",")
                 "\n"
                 (string-join (cdr scope) ",")))

;; Turn a network rule into the policy bundle's mode-rule alist.  Arrays are
;; vectors because that is what the JSON encoder writes as a JSON array.
(define (network-rule->alist rule)
  (append
   (list (cons "action" (symbol->string (network-rule-action rule)))
         (cons "pattern" (network-rule-host rule)))
   (if (network-rule-path rule)
     (list (cons "path" (network-rule-path rule)))
     '())
   (if (pair? (network-rule-domains rule))
     (list (cons "domains" (list->vector (network-rule-domains rule))))
     '())
   (if (pair? (network-rule-exclude-domains rule))
     (list (cons "exclude-domains"
                 (list->vector (network-rule-exclude-domains rule))))
     '())
   (if (network-rule-party rule)
     (list (cons "party" (symbol->string (network-rule-party rule))))
     '())
   (if (pair? (network-rule-types rule))
     (list (cons "types" (list->vector (network-rule-types rule))))
     '())))

(define* (adblock-compile texts #:key (allow '()))
  "Compile filter-list @var{texts} into one engine-neutral rule set.

@var{texts} is a list of strings in Adblock Plus (EasyList) syntax, hosts-file
syntax, or bare hostnames per line.  The compiler keeps the rules the policy
bundle can enforce without guessing: host-anchored block rules
(@code{||host^}), path rules (@code{||host/ads/}), options the contract carries
(@code{$domain=}, @code{$third-party} and @code{$first-party}, and the resource
types @code{script}, @code{image}, @code{stylesheet}, @code{font}, @code{media},
@code{subdocument}, @code{xmlhttprequest} and @code{ping}), allow rules
(@code{@@...}), hosts-file entries, bare hostnames, generic element-hiding
rules (@code{##selector}), site-scoped hiding
(@code{example.com##selector}, @code{~example.com##selector}) and hiding
exceptions (@code{example.com#@#selector}).

Exceptions, including the host patterns in @var{allow} such as the
@code{adblock-allow} row, compile to @code{allow} rules and win over every
matching block rule; an allow rule scoped by path or options carves only the
requests it matches.  A selector's hide and exception domains are resolved into
disjoint sites on the content rules.

Rules this compiler cannot apply faithfully are counted by reason in
@code{adblock-skipped} instead of being widened: @code{option} (another option,
a negated resource type or a mixed include/exclude @code{$domain=} list),
@code{path} (a path pattern with a wildcard or separator), @code{pattern}
(another network pattern, wildcard or regular expression),
@code{cosmetic-extended}, @code{scriptlet}, and @code{invalid} (a malformed
hosts entry, selector or domain list).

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
        (hide-table (make-hash-table))
        (exception-table (make-hash-table))
        (skip-table (make-hash-table)))

    (define (add-rule! table rule)
      (hash-set! table (network-rule-key rule) rule))
    (define (add-block! rule) (add-rule! block-table rule))
    (define (add-allow! rule) (add-rule! allow-table rule))
    (define (add-hide! selector scope)
      (hash-set! hide-table selector
                 (cons scope (or (hash-ref hide-table selector) '()))))
    (define (add-exception! selector scope)
      (hash-set! exception-table selector
                 (cons scope (or (hash-ref exception-table selector) '()))))
    (define (skip! reason)
      (hash-set! skip-table reason (1+ (or (hash-ref skip-table reason) 0))))

    ;; A bare hostname or hosts-file line becomes a block rule; skip reserved
    ;; hosts and return the rule through `add-block!' when valid.
    (define (parse-host-token-done! token)
      (let ((host (normalize-host token)))
        (cond
          [(not host) (skip! 'invalid)]
          [(member host %reserved-hosts) #t]
          [else
           (add-block! (%make-network-rule 'block host #f '() '() #f '()))])))

    (define (parse-other-line! line)
      (let* ((uncommented (string-trim-both (without-comment line)))
             (tokens (string-tokenize uncommented)))
        (cond
          [(null? tokens) #t]
          [(hosts-address? (car tokens))
           (for-each parse-host-token-done! (cdr tokens))]
          [(and (null? (cdr tokens)) (normalize-host (car tokens)))
           (parse-host-token-done! (car tokens))]
          [(or (string-prefix? "@@" uncommented)
             (string-prefix? "||" uncommented))
           (let ((rule (parse-network-line! uncommented skip!)))
             (when rule
               (if (eq? (network-rule-action rule) 'allow)
                 (add-allow! rule)
                 (add-block! rule))))]
          [else (skip! 'pattern)])))

    ;; One cosmetic rule: split at its marker, validate the optional domain
    ;; list and selector, and file the scope under the selector.
    (define (parse-cosmetic! line marker add!)
      (let* ((marker-index (string-contains line marker))
             (domains-text (substring line 0 marker-index))
             (selector (string-trim-both
                        (substring line (+ marker-index
                                           (string-length marker)))))
             (domains (parse-cosmetic-domains
                       (string-trim-both domains-text))))
        (cond
          [(not domains) (skip! 'invalid)]
          [(not (valid-selector? selector)) (skip! 'invalid)]
          [else (add! selector domains)])))

    (define (parse-line! raw-line)
      (let ((line (string-trim-both raw-line)))
        (cond
          [(string-null? line) #t]
          [(string-prefix? "!" line) #t]
          [(and (string-prefix? "[" line) (string-suffix? "]" line)) #t]
          [(or (string-contains line "##+js(")
             (string-contains line "#@+js("))
           (skip! 'scriptlet)]
          [(or (string-contains line "#?#")
             (string-contains line "#$#")
             (string-contains line "#%#"))
           (skip! 'cosmetic-extended)]
          [(string-contains line "#@#")
           (parse-cosmetic! line "#@#" add-exception!)]
          [(string-contains line "##")
           (parse-cosmetic! line "##" add-hide!)]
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
           [else
            (add-allow! (%make-network-rule 'allow host #f '() '() #f '()))])))
     allow)

    (let* ((raw-blocks
            (sort (hash-map->list (lambda (key rule) rule) block-table)
                  (lambda (left right)
                    (string<? (network-rule-key left)
                              (network-rule-key right)))))
           (raw-allows
            (sort (hash-map->list (lambda (key rule) rule) allow-table)
                  (lambda (left right)
                    (string<? (network-rule-key left)
                              (network-rule-key right)))))
           (host-only-blocks (make-hash-table)))
      (for-each (lambda (rule)
                  (when (host-only-rule? rule)
                    (hash-set! host-only-blocks (network-rule-host rule) #t)))
                raw-blocks)
      ;; A scoped block is redundant when a host-only block matches its host or
      ;; an ancestor; a host-only block is redundant only under a strict parent.
      (define (redundant-block? rule)
        (any (lambda (parent)
               (and (hash-ref host-only-blocks parent)
                 (not (and (string=? parent (network-rule-host rule))
                           (host-only-rule? rule)))))
             (host-parents (network-rule-host rule))))
      (let* ((block-rules (remove redundant-block? raw-blocks))
             (selectors
              (sort (hash-map->list (lambda (key value) key) hide-table)
                    string<?)))
        (let loop ((rest selectors)
                   (hidden-selectors '())
                   (scope-groups '()))
          (if (null? rest)
            (let* ((groups
                    (sort scope-groups
                          (lambda (left right)
                            (string<? (car left) (car right)))))
                   (skipped
                    (filter-map (lambda (reason)
                                  (let ((count (hash-ref skip-table reason)))
                                    (and count (> count 0)
                                         (cons reason count))))
                                %skip-reasons)))
              (%make-adblock-compilation
               block-rules raw-allows
               (sort (delete-duplicates hidden-selectors string=?)
                     string<?)
               (map (lambda (entry)
                      (cons (cadr entry)
                            (sort (delete-duplicates (cddr entry) string=?)
                                  string<?)))
                    groups)
               skipped))
            (let* ((selector (car rest))
                   (hide-scopes (hash-ref hide-table selector))
                   (exception-scopes
                    (or (hash-ref exception-table selector) '()))
                   (scopes (effective-selector-scopes
                            hide-scopes exception-scopes)))
              (if (null? scopes)
                (loop (cdr rest) hidden-selectors scope-groups)
                (let* ((hidden-selectors (cons selector hidden-selectors))
                       (scope-groups
                        (fold (lambda (scope groups)
                                (let* ((key (scope-key scope))
                                       (existing (assoc key groups)))
                                  (if existing
                                    (begin
                                      (set-cdr! existing
                                                (cons scope
                                                      (cons selector
                                                            (cddr existing))))
                                      groups)
                                    (append groups
                                            (list (cons key
                                                        (cons scope
                                                              (list selector))))))))
                              scope-groups
                              scopes)))
                  (loop (cdr rest) hidden-selectors scope-groups))))))))))

(define (adblock-intercept-rules compilation)
  "Return the intercept rules @var{compilation} contributes.

Every block rule comes first, in host order, and every allow rule after it, so
an engine that applies rules in order gives the allow rule the last word.  Each
rule is the policy bundle's mode-rule shape: an alist with string keys
@code{action} (@code{block} or @code{allow}) and @code{pattern}, plus the
optional @code{path}, @code{domains}, @code{exclude-domains}, @code{party} and
@code{types} keys the rule carries."
  (check-compilation 'adblock-intercept-rules compilation)
  (map network-rule->alist
       (append (%adblock-block-rules compilation)
               (%adblock-allow-rules compilation))))

(define (adblock-content-rules compilation)
  "Return the content rules @var{compilation} contributes.

Selectors with the same effective site scope share one CSS sheet: one
@code{display: none !important} rule per selector, so one selector the engine
cannot parse does not take the others down with it.  A scoped sheet carries
@code{sites} and/or @code{exclude-sites} vectors; a generic sheet carries
neither.  When the compilation hides nothing the answer is the empty list,
because a mode with no element-hiding rules must add no empty sheet."
  (check-compilation 'adblock-content-rules compilation)
  (let ((scopes (%adblock-scopes compilation)))
    (if (null? scopes)
      '()
      (map (lambda (entry)
             (let* ((scope (car entry))
                    (selectors (cdr entry))
                    (sites (car scope))
                    (excludes (cdr scope)))
               (append
                (list
                 (cons "kind" "css")
                 (cons "text"
                       (string-concatenate
                        (map (lambda (selector)
                               (string-append
                                selector " { display: none !important; }\n"))
                             selectors))))
                (if (pair? sites)
                  (list (cons "sites" (list->vector sites)))
                  '())
                (if (pair? excludes)
                  (list (cons "exclude-sites" (list->vector excludes)))
                  '()))))
           scopes))))
