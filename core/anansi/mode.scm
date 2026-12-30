;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Modes: a file that adds behaviour to a buffer (README.md, the object model and
;; 4.9; task M3-01).
;;
;; A mode is what makes this browser programmable instead of configurable.  The
;; design's one sentence about it (the object model) describes a class with slots,
;; =enable=/=disable= generics, a keymap, declared events and declared
;; capabilities, and says that "modes compose in priority order; =describe-mode=
;; reports conflicts".  This module keeps that shape without the class: a mode
;; is a value, its callbacks are ordinary procedures, and composition is a
;; function over values:
;;
;;   name          a symbol, the name `M-x' will list and a report prints;
;;   documentation what the mode is for, one paragraph a person reads;
;;   keymap        the keys the mode claims, or #f when it claims none.  It is a
;;                 keymap of `(anansi keys)', built with the same `define-key'
;;                 a user would use, so a mode's keys are compiled by the one
;;                 grammar the host already routes;
;;   priority      a whole number.  Higher wins.  It is what decides between two
;;                 enabled modes that claim one key, and it is the only ordering
;;                 this module reads;
;;   events        the engine and core events the mode wants delivered; the file
;;                 defines the hook and adds its handler once when it loads (M3-02);
;;                 enable/disable are per buffer and do not touch the session's hook
;;                 registry, and declaring them is how M3-06's policy bundle can keep
;;                 forwarding only what somebody is listening to;
;;   capabilities  what the mode may ask the platform for (`network',
;;                 `filesystem', `clipboard', ...; M3-06 and the testing and CI chapter),
;; declared
;;                 so `describe-mode' can show them and `--dump-policy' can
;;                 account for them;
;;   intercept     the request rules the mode compiles into the policy bundle's
;;                 `intercept' section (M3-08): a blocklist entry, an upgrade from
;;                 http to https, or a header rewrite (M6-01b).  The host applies
;;                 them; no request crosses into Lisp (compiled policy);
;;   content       the sheets and scripts the mode compiles into the bundle's
;;                 `content' section (M3-08): user CSS, the dark sheet, or a
;;                 script.  They are data for the same reason: a page's content
;;                 path is never Scheme;
;;   hints         the element-hint rules the core compiles into the script
;;                 `hint' evaluates (ADR-094's update): an `include' selector to
;;                 hint more than the base set, or an `exclude' selector to hint
;;                 less.  They are alists like intercept and content rules, so a
;;                 mode adds or removes hintable elements the same way it adds a
;;                 content rule;
;;   enable        an optional procedure run when the mode is enabled on a
;;                 buffer, called as `(enable session buffer mode)';
;;   disable       an optional procedure run when it is disabled, same arguments.
;;
;; *A mode is a value, not a service.*  Nothing here opens a socket, reads a file
;; or keeps a global: `make-mode' builds a mode, `define-mode' files one under a
;; name in a registry the session owns, and `compose-modes' turns the enabled ones
;; into a keymap.  A mode's own per-buffer state lives in the buffer's variables
;; (`buffer-variables', M1-08's slot), which is the one place a buffer-local value
;; can live without a second registry to disagree with the first.
;;
;; *The base scheme is a layer, and a mode is another.*  A buffer's keys are the
;; session's key scheme (emacs, cua or vi) with the enabled modes laid over it.
;; The scheme is the lowest layer on purpose: a mode that bound `g' means to take
;; `g' from the browser for this buffer, and refusing that would be refusing the
;; feature.  Between two modes the answer is priority -- higher wins -- and two
;; modes of equal priority are ordered by when they were enabled, the later one
;; winning, because a person who turned a mode on last is asking for it now.
;;
;; *A conflict is a value, and it is reported.*  Composition never guesses and
;; never throws a mode away silently.  When two layers disagree about a key -- both
;; bind it to different commands, one binds a sequence the other holds as a prefix,
;; or one gives a chord to the page that the other bound -- the higher layer wins
;; and a conflict records the sequence, the winner, the loser and the kind of
;; disagreement.  `describe-modes' prints them, and `describe-mode' (the command)
;; shows the same rows in the echo area.  A conflict between two modes is the
;; design's own example: two modes claiming one key resolve by priority and the
;; report says which one lost.
;;
;; *Why the composed keymap is rebuilt rather than patched.*  The host routes one
;; snapshot (the key routing), and a snapshot with a prefix relation in it would make
;; the host guess whether a keystroke is waiting or done.  So composition computes
;; the final binding list first -- dropping every lower binding a higher one
;; shadows, including the ones that only stand in a prefix relation -- and only
;; then builds a fresh keymap from it.  The result is a keymap like any other:
;; `keymap-ref', `keymap-snapshot' and `describe-key' read it, and nothing in the
;; host learns that modes exist.
;;
;; Nothing here runs on a frame or an input path (invariant 2): a mode is composed
;; when it is enabled or disabled or focus moves, never when a key is pressed.
;; Nothing here names an OS, an absolute path or an environment variable
;; (invariant 12).

(define-module (anansi mode)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (anansi keys)
  #:export (make-mode
            mode?
            mode-name
            mode-documentation
            mode-keymap
            mode-priority
            mode-events
            mode-capabilities
            mode-capability-vocabulary
            mode-intercept
            mode-content
            mode-hints
            mode-intercept-rules
            mode-content-rules
            mode-hint-rules
            mode-enable
            mode-disable
            make-mode-registry
            mode-registry?
            define-mode
            mode-registry-ref
            mode-registry-modes
            mode-registry-snapshot
            restore-mode-registry!
            compose-modes
            composition?
            composition-keymap
            composition-conflicts
            describe-modes))

;; ====== Refusing, not guessing ======

;; Raise a `mode-error' naming the refusing procedure, the sentence a human reads
;; and the values it talks about.  The key is the mode layer's own, so a caller can
;; catch a bad mode with `(catch 'mode-error ...)' and not every error in the
;; process.
(define (refuse procedure message . arguments)
  (apply scm-error 'mode-error procedure message arguments (list #f)))

;; ====== A docstring is a sentence ======

;; Whether VALUE says something: the empty string and a line of spaces are both
;; "no documentation" written differently, and a mode whose description is blank
;; is a mode `describe-mode' cannot describe.  The same rule `define-command'
;; applies, stated here rather than imported so that the two layers can change
;; their sentences independently.
(define (documentation? value)
  (and (string? value)
    (let loop ((index 0))
      (cond
        [(= index (string-length value)) #f]
        [(char-whitespace? (string-ref value index)) (loop (+ index 1))]
        [else #t]))))

;; ====== Checks for the slots that have a vocabulary ======

;; A list of symbols with no repeats, or a refusal naming the slot.  Events and
;; capabilities are declarations a report prints and a later policy bundle reads;
;; a duplicate would be a declaration counted twice and a non-symbol would be one
;; nobody can compare.
(define (check-symbol-list procedure slot value)
  (unless (and (list? value) (every symbol? value))
    (refuse procedure
            "a mode's ~a is a list of symbols, not ~s"
            slot
            value))
  (unless (= (length value) (length (delete-duplicates value)))
    (refuse procedure "a mode's ~a names something twice: ~s" slot value))
  value)

;; The five capabilities a mode may declare (the security and privacy chapter
;; in `docs/quality.md`; M7-06's R-3).  A closed vocabulary: a declaration is what the core
;; prompts for and a
;; person grants, so a name nobody can grant -- a typo, or a word from a later
;; release -- would be a capability that is silently never asked about.  The list
;; is the one the security chapter and the mode docstrings already name, spelled
;; once here so the check and the docs cannot drift.
(define %capability-vocabulary '(network filesystem clipboard page-write process))

(define (mode-capability-vocabulary)
  "Return the capabilities a mode may declare, as a list of symbols.

It is the closed vocabulary of `docs/quality.md' the security and privacy chapter and
`docs/security.md': @code{network}, @code{filesystem}, @code{clipboard},
@code{page-write} and @code{process}.  `make-mode' refuses a capability outside
it by name, and the grant a person gives is asked for by one of these words.

@example
(mode-capability-vocabulary)
@result{} (network filesystem clipboard page-write process)
@end example"
  %capability-vocabulary)

;; A list of declared capabilities: symbols, no repeats, and every one of them in
;; the vocabulary.  A name outside it is refused naming the five, because the
;; prompt a person answers is built from them.
(define (check-capability-list procedure value)
  (check-symbol-list procedure "capabilities" value)
  (for-each
   (lambda (capability)
     (unless (memq capability %capability-vocabulary)
       (refuse procedure
               "a mode's capabilities are the five a person can grant (~a), not ~s"
               (string-join (map symbol->string %capability-vocabulary) ", ")
               capability)))
   value)
  value)

;; A callback is a procedure or #f.  It is checked here rather than at call
;; time because a callback is the one place a mode's author writes code the
;; session runs, and a value that is not a procedure should be refused where the
;; mode is defined, not inside `enable-mode' with a record error.
(define (check-callback procedure slot value)
  (unless (or (not value) (procedure? value))
    (refuse procedure "a mode's ~a is a procedure or #f, not ~s" slot value))
  value)

;; ====== The rules a mode compiles for the host (M3-08) ======

;; A rule is an alist with string keys and string values, because it becomes one
;; JSON object in the policy bundle and the bundle is data the host executes.  A
;; symbol key would encode as a string the host never asked for, and a procedure
;; in a rule would be Scheme on a request path -- the one thing compiled policy
;; forbids.
;;
;; The shapes are closed on purpose.  An action the host does not implement is a
;; rule that would be ignored in the engine, where nobody reads a sentence; so a
;; mode that says `blockd' is refused where it is defined.

;; The intercept actions a mode may compile.
(define %intercept-actions '("block" "allow" "upgrade" "redirect" "headers"))

;; The party values an intercept rule may name.
(define %intercept-parties '("first-party" "third-party"))

;; The resource types an intercept rule may name: the closed set both engine
;; adapters recognise and the host matcher applies.
(define %intercept-types
  '("script" "image" "stylesheet" "font" "media"
    "subdocument" "xmlhttprequest" "ping"))

;; The content kinds a mode may compile.
(define %content-kinds '("css" "script"))

;; The element-hint actions a mode may compile (ADR-094's update).
(define %hint-actions '("include" "exclude"))

;; When a content script runs, if it says.  A sheet is injected wherever it
;; applies, so a kind of `css' ignores this key; a script may ask for the
;; document's start or its end, which is the vocabulary a preload script has.
(define %content-whens '("document-start" "document-end"))

;; The keys each kind of rule may carry, and the ones it must.  Anything else is
;; refused by name rather than dropped: a rule whose author meant something the
;; host does not read is a policy that silently does nothing.
;;
;; Every entry is a string key and a string value, with two exceptions: a key
;; in ALIST-KEYS holds an alist of `(name . value)' pairs instead, and a key in
;; VECTOR-KEYS holds a non-empty vector of non-empty strings, which is the JSON
;; array shape the policy bundle carries for domains, types and sites.  Those
;; entries are the caller's to check -- `check-intercept-rule' and
;; `check-content-rule' refuse a bad one by name -- so the string-pair rule is
;; loosened for exactly those keys and for no other rule.
(define (string-vector-value? value)
  (and (vector? value)
    (> (vector-length value) 0)
    (every (lambda (entry)
             (and (string? entry) (not (string-null? entry))))
           (vector->list value))))

(define* (rule-keys procedure slot allowed required rule
                    #:key (alist-keys '()) (vector-keys '()))
  (unless (and (list? rule) (every pair? rule))
    (refuse procedure "a mode's ~a rule is an alist, not ~s" slot rule))
  (for-each (lambda (entry)
              (unless (and (string? (car entry))
                        (or (string? (cdr entry))
                          (member (car entry) alist-keys)
                          (and (member (car entry) vector-keys)
                            (string-vector-value? (cdr entry)))))
                (refuse procedure
                        "a mode's ~a rule holds string keys and string values, not ~s"
                        slot
                        entry)))
            rule)
  (let ((given (map car rule)))
    (for-each (lambda (name)
                (unless (member name allowed)
                  (refuse procedure
                          "a mode's ~a rule has the key ~s; it may have ~s"
                          slot
                          name
                          allowed)))
              given)
    (for-each (lambda (name)
                (unless (member name given)
                  (refuse procedure
                          "a mode's ~a rule has no ~s key: ~s"
                          slot
                          name
                          rule)))
              required)))

;; Whether ENTRY is one header: a `(name . value)' pair of two strings.
(define (header-entry? entry)
  (and (pair? entry) (string? (car entry)) (string? (cdr entry))))

;; The sentence a bad headers entry is refused with, spelled once: a header is
;; data the host writes, so the entry it cannot write is named and not dropped.
(define (refuse-header-entry procedure entry)
  (refuse procedure
          "a mode's intercept rule's headers entry is a (name . value) pair of strings, not ~s"
          entry))

;; The headers a `headers' rule carries: an alist of `(name . value)' pairs, every
;; name a non-empty string and every value a string.  A value may be empty, because
;; HTTP has headers that say nothing; a name may not, because a header with no name
;; is not a header.  The order is kept as written: it is the order the host writes
;; them in.
(define (check-intercept-headers procedure headers)
  (unless (list? headers)
    (refuse-header-entry procedure headers))
  (when (null? headers)
    (refuse procedure "a mode's intercept rule has an empty headers list"))
  (for-each (lambda (entry)
              (unless (header-entry? entry)
                (refuse-header-entry procedure entry))
              (when (string-null? (car entry))
                (refuse procedure "a mode's intercept rule has an empty header name")))
            headers)
  headers)

;; One intercept rule, refused by name when it is not one of the shapes the
;; host executes: `block' (a pattern the engine must not fetch), `allow' (an
;; exception that wins over matching blocks), `upgrade' (a pattern whose http
;; requests go out as https), `redirect' (send matching requests to `to'), and
;; `headers' (a pattern whose matching requests the host adds its own headers
;; to, in its resource handler; M6-01b).  Optional matchers are `path',
;; `domains', `exclude-domains', `party' and `types'.  Only a headers rule
;; carries `headers', only a redirect rule carries `to', and a key no action
;; reads is refused rather than silently carried.
(define (check-intercept-rule procedure rule)
  (rule-keys procedure
             "intercept"
             '("action" "pattern" "path" "domains" "exclude-domains"
               "party" "types" "to" "headers")
             '("action" "pattern")
             rule
             #:alist-keys '("headers")
             #:vector-keys '("domains" "exclude-domains" "types"))
  (let ((action (assoc-ref rule "action"))
        (pattern (assoc-ref rule "pattern"))
        (path (assoc-ref rule "path"))
        (domains (assoc-ref rule "domains"))
        (excludes (assoc-ref rule "exclude-domains"))
        (party (assoc-ref rule "party"))
        (types (assoc-ref rule "types"))
        (to (assoc "to" rule))
        (headers (assoc "headers" rule)))
    (unless (member action %intercept-actions)
      (refuse procedure
              "a mode's intercept action is one of ~s, not ~s"
              %intercept-actions
              action))
    (when (string-null? pattern)
      (refuse procedure "a mode's intercept rule has an empty pattern"))
    (when (and path (not (string-prefix? "/" path)))
      (refuse procedure
              "a mode's intercept rule's path starts with '/', not ~s" path))
    (when (and domains (not (string-vector-value? domains)))
      (refuse procedure
              "a mode's intercept rule's domains is a non-empty vector of \
non-empty strings, not ~s"
              domains))
    (when (and excludes (not (string-vector-value? excludes)))
      (refuse procedure
              "a mode's intercept rule's exclude-domains is a non-empty vector \
of non-empty strings, not ~s"
              excludes))
    (when (and party (not (member party %intercept-parties)))
      (refuse procedure
              "a mode's intercept rule's party is one of ~s, not ~s"
              %intercept-parties
              party))
    (when (and types
               (or (not (string-vector-value? types))
                 (not (every (lambda (type) (member type %intercept-types))
                             (vector->list types)))))
      (refuse procedure
              "a mode's intercept rule's types is a non-empty vector from ~s, not ~s"
              %intercept-types
              types))
    (cond
      [(string=? action "headers")
       (unless headers
         (refuse procedure "a mode's intercept headers rule has no headers key"))
       (when to
         (refuse procedure
                 "a mode's intercept headers rule carries a to key, \
and only a redirect rule does"))
       (check-intercept-headers procedure (cdr headers))]
      [(string=? action "redirect")
       (unless to
         (refuse procedure "a mode's intercept redirect rule has no to key"))
       (when (string-null? (cdr to))
         (refuse procedure "a mode's intercept redirect rule has an empty to"))
       (when headers
         (refuse procedure
                 "a mode's intercept redirect rule carries a headers key, \
and only a headers rule does"))]
      [else
       (when headers
         (refuse procedure
                 "a mode's intercept ~a rule carries a headers key, \
and only a headers rule does"
                 action))
       (when to
         (refuse procedure
                 "a mode's intercept ~a rule carries a to key, \
and only a redirect rule does"
                 action))])
    rule))

;; One content rule: a sheet or a script, given as text or as the URL of a file
;; the host reads.  `css' is the user CSS and the dark sheet; `script' is what
;; later modes inject, and it is here now so that the vocabulary does not grow a
;; second time.
(define (check-content-rule procedure rule)
  (rule-keys procedure
             "content"
             '("kind" "text" "url" "when" "sites" "exclude-sites")
             '("kind")
             rule
             #:vector-keys '("sites" "exclude-sites"))
  (let ((kind (assoc-ref rule "kind"))
        (text (assoc-ref rule "text"))
        (url (assoc-ref rule "url"))
        (when-value (assoc-ref rule "when"))
        (sites (assoc-ref rule "sites"))
        (excludes (assoc-ref rule "exclude-sites")))
    (unless (member kind %content-kinds)
      (refuse procedure
              "a mode's content kind is one of ~s, not ~s"
              %content-kinds
              kind))
    (unless (or (and text (not url)) (and url (not text)))
      (refuse procedure
              "a mode's content rule carries exactly one of text and url, not ~s"
              rule))
    (when (and text (string-null? text))
      (refuse procedure "a mode's content rule has empty text"))
    (when (and url (string-null? url))
      (refuse procedure "a mode's content rule has an empty url"))
    (when (and when-value (not (member when-value %content-whens)))
      (refuse procedure
              "a mode's content `when' is one of ~s, not ~s"
              %content-whens
              when-value))
    (when (and sites (not (string-vector-value? sites)))
      (refuse procedure
              "a mode's content rule's sites is a non-empty vector of non-empty strings, not ~s"
              sites))
    (when (and excludes (not (string-vector-value? excludes)))
      (refuse procedure
              "a mode's content rule's exclude-sites is a non-empty vector \
of non-empty strings, not ~s"
              excludes))
    rule))

;; One element-hint rule: an `include' or `exclude' selector.  The collect
;; script `(anansi hint)' builds adds an include selector to the hintable set and
;; skips any element an exclude selector matches or contains, so a mode can say
;; "also hint [data-hint]" or "never hint a field inside .login" with the same
;; alist shape as the other rule sections.
(define (check-hint-rule procedure rule)
  (rule-keys procedure
             "hints"
             '("action" "selector")
             '("action" "selector")
             rule)
  (let ((action (assoc-ref rule "action"))
        (selector (assoc-ref rule "selector")))
    (unless (member action %hint-actions)
      (refuse procedure
              "a mode's hint action is one of ~s, not ~s"
              %hint-actions
              action))
    (when (string-null? (string-trim-both selector))
      (refuse procedure "a mode's hint rule has an empty selector"))
    rule))

;; The rules a mode declares for one slot: either a list of rules, validated
;; here, or a procedure that answers one.  A procedure is what a mode whose rules
;; depend on the configuration uses (M3-08's blocklist reads its patterns from
;; the `blocklist' row), and it is called with `(session buffer mode)` when the
;; policy bundle is compiled -- never on a request path and never per keystroke.
(define (check-rule-source procedure slot check value)
  (cond
    [(procedure? value) value]
    [(list? value)
     (for-each (lambda (rule) (check procedure rule)) value)
     value]
    [else
      (refuse procedure
              "a mode's ~a is a list of rules or a procedure, not ~s"
              slot
              value)]))

;; Check one produced rule list, so a procedure's answer gets the same scrutiny
;; as a declared list.
(define (check-produced-rules procedure slot check value)
  (unless (list? value)
    (refuse procedure "a mode's ~a procedure answered ~s, not a list" slot value))
  (for-each (lambda (rule) (check procedure rule)) value)
  value)

;; Resolve the rules SLOT of MODE for SESSION and BUFFER.  It is the one reader
;; the policy bundle compiles from: a declared list comes back as itself, and a
;; producer is called once, with its answer validated like a declared list.  A
;; producer that asks for the bundle it is compiling would recurse; the rule is
;; the same one `enable-mode' has for its callbacks, and the refusal names it.
(define (rules-of procedure slot source check session buffer mode)
  (cond
    [(not source) '()]
    [(procedure? source)
     (check-produced-rules procedure
                           slot
                           check
                           (source session buffer mode))]
    [else source]))

;; ====== The record ======

;; One mode, with the slots the object model gives it.  The field getters carry a `%'
;; so that every export below is a documented procedure of this module's own, and
;; the callbacks are readers like every other slot: `enable-mode' calls them, a
;; mode's author writes them, and nothing else needs to run one behind the
;; session's back.
(define-record-type <mode>
  (%make-mode name documentation keymap priority events capabilities intercept
              content hints enable disable)
  %mode?
  (name %mode-name)
  (documentation %mode-documentation)
  (keymap %mode-keymap)
  (priority %mode-priority)
  (events %mode-events)
  (capabilities %mode-capabilities)
  (intercept %mode-intercept)
  (content %mode-content)
  (hints %mode-hints)
  (enable %mode-enable)
  (disable %mode-disable))

;; ====== Building one ======

(define* (make-mode name documentation
                    #:key (keymap #f)
                    (priority 0)
                    (events '())
                    (capabilities '())
                    (intercept '())
                    (content '())
                    (hints '())
                    (enable #f)
                    (disable #f))
  "Return a new mode called @var{name}.

@var{name} is a symbol -- the name `M-x' will list and a report prints -- and
@var{documentation} is what the mode is for, a non-empty string.  A mode without
one is refused here, for the same reason `define-command' refuses an undocumented
command: a thing a user cannot discover is a thing that will surprise them.

@var{keymap} is the keys the mode claims, or @code{#f} for a mode that adds
behaviour and no keys.  It is an ordinary keymap of `(anansi keys)'; a mode
builds one with `make-keymap' and `define-key', exactly as a user would.
@var{priority} is a whole number, and the higher it is the later the mode's
bindings are laid over the layers below it -- which is how two modes that claim
one key resolve, and why @code{describe-modes} can say which one lost.
@var{events} and @var{capabilities} are the declarations the object model gives a mode:
the events it wants delivered and what it may ask the platform for.

@var{intercept} and @var{content} are the rules the mode compiles into the
policy bundle's `intercept' and `content' sections (M3-08).  An intercept rule is
an alist with an @code{action} and a @code{pattern}: @code{block} refuses to fetch
a matching request, @code{upgrade} sends a matching http request as https, and
@code{headers} carries its own @code{headers} alist of name/value pairs, which the
host applies to matching requests in its own resource handler (M6-01b) -- the core
compiles the rule and nothing more.  A content rule is an alist with a @code{kind}
(@code{css} or @code{script}) and exactly one of @code{text} or @code{url}, plus
an optional @code{when} of @code{document-start} or @code{document-end}.  Both may
also be a procedure called as @code{(RULES session buffer mode)} when the bundle
is compiled, which is how a mode whose rules come from the configuration (the
blocklist's patterns, the user CSS file) declares them.  The host executes the
rules; no request and no page text crosses into Lisp.

@var{hints} is the mode's element-hint policy (ADR-094's update): an alist rule
per entry with an @code{action} of @code{include} or @code{exclude} and a CSS
@code{selector}.  An include selector joins the elements `hint' labels; an
element an exclude selector matches (or contains) is skipped.  Like the other
rule sections it may be a procedure called as @code{(RULES session buffer mode)}
when `hint' builds its page script.

@var{enable} and @var{disable} are optional callbacks, called as
@code{(@var{enable} session buffer mode)} when the mode is turned on for a buffer
and with the same three arguments when it is turned off.  They are where a mode
does the work it names -- registering a hook (M3-02), asking the host for
something -- and the session calls them in that order: enable before the buffer
records the mode, disable while the buffer still claims it, so a callback that
fails leaves the mode enabled rather than half removed.

@example
(make-mode 'blocklist
           \"Block network requests matching RULES.\"
           #:keymap keys
           #:priority 20
           #:events '(view.load-changed)
           #:capabilities '(network)
           #:intercept (list (list (cons \"action\" \"block\")
                                   (cons \"pattern\" \"ads.example.com\"))))
@end example

An intercept rule may also carry the optional matchers `path' (a literal URL
path prefix), `domains' and `exclude-domains' (vectors of page hosts), `party'
(`first-party' or `third-party' for the page), and `types' (a vector of
resource types: `script', `image', `stylesheet', `font', `media',
`subdocument', `xmlhttprequest', `ping').  An `allow' rule is an exception
that wins over a matching block rule.  A redirect rule names its destination
in `to`.

A content rule may carry `sites' and `exclude-sites', vectors of page hosts the
sheet or script applies to and the hosts it excludes.

A headers rule is the one intercept rule that carries a second alist, so a mode
that rewrites headers spells it as one entry more:

@example
(make-mode 'nosniff
           \"Ask example.com for same-origin responses only.\"
           #:capabilities '(network)
           #:intercept (list (list (cons \"action\" \"headers\")
                                   (cons \"pattern\" \"example.com\")
                                   (cons \"headers\"
                                         (list (cons \"X-Frame-Options\"
                                                     \"sameorigin\"))))))
@end example"
  (unless (symbol? name)
    (refuse 'make-mode "a mode's name is a symbol, not ~s" name))
  (unless (documentation? documentation)
    (refuse 'make-mode
            "the mode ~s has no documentation: a mode nobody can describe is undiscoverable"
            name))
  (when keymap
    (unless (keymap? keymap)
      (refuse 'make-mode "a mode's keymap is a keymap or #f, not ~s" keymap)))
  (unless (integer? priority)
    (refuse 'make-mode "a mode's priority is a whole number, not ~s" priority))
  (%make-mode name
              documentation
              keymap
              priority
              (check-symbol-list 'make-mode "events" events)
              (check-capability-list 'make-mode capabilities)
              (check-rule-source 'make-mode "intercept" check-intercept-rule intercept)
              (check-rule-source 'make-mode "content" check-content-rule content)
              (check-rule-source 'make-mode "hints" check-hint-rule hints)
              (check-callback 'make-mode "enable" enable)
              (check-callback 'make-mode "disable" disable)))

;; ====== Reading one ======

(define (mode? value)
  "Return @code{#t} when @var{value} is a mode.

A mode is what @code{make-mode} returns and @code{define-mode} files away;
nothing else in the core is one."
  (%mode? value))

(define (mode-name mode)
  "Return @var{mode}'s name, as the symbol it is defined and enabled by.

It is the name `M-x' will complete over, the name a report prints and the name a
buffer records in @code{buffer-modes}.  Two modes may not share it."
  (%mode-name mode))

(define (mode-documentation mode)
  "Return @var{mode}'s documentation, as the paragraph a user reads.

It is never absent: @code{make-mode} refuses a mode without one, so everything a
registry holds can be described."
  (%mode-documentation mode))

(define (mode-keymap mode)
  "Return @var{mode}'s keymap, or @code{#f} when it claims no keys.

The keymap is the one the mode was built with, not a copy: a mode is a value and
its keys are part of it.  Composition reads it through @code{keymap-bindings} and
@code{keymap-passthrough}, so a binding the mode made after it was defined is in
the next composition and not in a snapshot taken at definition time."
  (%mode-keymap mode))

(define (mode-priority mode)
  "Return @var{mode}'s priority, as a whole number.

Higher wins.  Two modes that claim one key resolve by this number, and the later
of two equal priorities wins because it was enabled last; @code{describe-modes}
reports which one won and which one lost."
  (%mode-priority mode))

(define (mode-events mode)
  "Return the events @var{mode} declares it wants delivered, as a list of symbols.

It is a declaration, not a subscription: a mode that wants them defines the hook
of the same name and adds its handler once when its file loads; enable/disable
run per buffer and do not touch the session's hook registry (M3-02).  M3-06's
policy bundle checks the declaration against the events the host forwards, but it
does not narrow forwarding yet.  `describe-mode' prints it so a user can see what
a mode touches."
  (%mode-events mode))

(define (mode-capabilities mode)
  "Return the capabilities @var{mode} declares, as a list of symbols.

They are what the mode may ask the platform for -- @code{network},
@code{filesystem}, @code{clipboard} and the rest of the testing and CI chapter's table -- and
they
are declared rather than discovered so that a policy bundle (M3-06) and a user
reading `describe-mode' can account for them."
  (%mode-capabilities mode))

(define (mode-intercept mode)
  "Return the request rules @var{mode} compiles, or the procedure that answers them.

The rules become the policy bundle's `intercept' section, which the host executes
on the request path (M3-08): an @code{action} of @code{block},
@code{upgrade} or @code{headers} and the @code{pattern} it applies to.  A
@code{headers} rule also carries a @code{headers} alist of name/value pairs, which
the host adds to the matching requests in its own resource handler (M6-01b) and
which the core only passes through.  A mode whose rules come from the
configuration declares a procedure instead, called as
@code{(RULES session buffer mode)} when the bundle is compiled;
`mode-intercept-rules' is the reader that resolves both."
  (%mode-intercept mode))

(define (mode-content mode)
  "Return the sheets and scripts @var{mode} compiles, or the procedure that answers them.

The rules become the policy bundle's `content' section, which the host injects
into the page (M3-08): a @code{kind} of @code{css} or @code{script} and its
@code{text} or @code{url}.  A mode whose sheet comes from a file declares a
procedure instead; `mode-content-rules' is the reader that resolves both."
  (%mode-content mode))

(define (mode-hints mode)
  "Return the element-hint rules @var{mode} compiles, or the procedure that answers them.

The rules are the mode's hint policy (ADR-094's update): an @code{action} of
@code{include} or @code{exclude} and the CSS @code{selector} it applies to.
`hint' and `hint-new-tab' compile the enabled modes' rules into the collect
script they evaluate, so a mode whose rules come from the configuration declares
a procedure instead; `mode-hint-rules' is the reader that resolves both."
  (%mode-hints mode))

(define (mode-intercept-rules mode session buffer)
  "Return @var{mode}'s intercept rules for @var{session} and @var{buffer}, resolved.

A declared list comes back as itself; a producer is called with
@code{(session buffer mode)} and its answer is validated like a declared list, so
a mode cannot smuggle a rule the host cannot execute into the bundle.  The result
is a fresh list, empty when the mode intercepts nothing."
  (unless (mode? mode)
    (refuse 'mode-intercept-rules "the rules of ~s are asked, and it is not a mode" mode))
  (rules-of 'mode-intercept-rules
            "intercept"
            (%mode-intercept mode)
            check-intercept-rule
            session
            buffer
            mode))

(define (mode-content-rules mode session buffer)
  "Return @var{mode}'s content rules for @var{session} and @var{buffer}, resolved.

This is the other half of `mode-intercept-rules', with the same rule: a declared
list comes back as itself, a producer is called once and its answer is checked.
The result is a fresh list, empty when the mode injects nothing."
  (unless (mode? mode)
    (refuse 'mode-content-rules "the rules of ~s are asked, and it is not a mode" mode))
  (rules-of 'mode-content-rules
            "content"
            (%mode-content mode)
            check-content-rule
            session
            buffer
            mode))

(define (mode-hint-rules mode session buffer)
  "Return @var{mode}'s element-hint rules for @var{session} and @var{buffer}, resolved.

A declared list comes back as itself, a producer is called once and its answer
is checked.  The result is a fresh list, empty when the mode leaves hinting as
the base selector defines it."
  (unless (mode? mode)
    (refuse 'mode-hint-rules "the rules of ~s are asked, and it is not a mode" mode))
  (rules-of 'mode-hint-rules
            "hints"
            (%mode-hints mode)
            check-hint-rule
            session
            buffer
            mode))

(define (mode-enable mode)
  "Return @var{mode}'s enable callback, or @code{#f}.

The callback is called as @code{(CALLBACK session buffer mode)} by `enable-mode'
when the mode is turned on for a buffer, before the buffer records that it is on.
It is a reader like the other slots and not a generic function: the session is the
only caller, and a second way to run it would be a second way to enable a mode."
  (%mode-enable mode))

(define (mode-disable mode)
  "Return @var{mode}'s disable callback, or @code{#f}.

The callback is called as @code{(CALLBACK session buffer mode)} by
`disable-mode' while the buffer still claims the mode, so a callback that fails
leaves the mode enabled rather than half removed; the name is dropped only after
the callback returns."
  (%mode-disable mode))

;; ====== The registry ======

;; The modes a session knows, as an alist of name to mode, newest first.  Newest
;; first makes a definition constant time and an enumeration one reverse; the
;; alist is small (a session has a few dozen modes at most) and a name is looked up
;; by `assq', the comparison a symbol deserves.  The registry is a value and not a
;; global for the same reason the command registry is: a test starts from an empty
;; one and the session owns the one a browser has.
(define-record-type <mode-registry>
  (%make-mode-registry entries)
  %mode-registry?
  (entries %mode-registry-entries %set-mode-registry-entries!))

(define (mode-registry? value)
  "Return @code{#t} when @var{value} is a mode registry.

A registry is what @code{make-mode-registry} returns and what @code{define-mode}
writes into; nothing else in the core is one."
  (%mode-registry? value))

(define (make-mode-registry)
  "Return an empty mode registry.

A registry is a value, not a global: `define-mode' writes into the one it is
handed, so a test starts from an empty one and the session holds the one its
buffers read.  Nothing is registered by default -- even the modes M3-08 ships are
files that register themselves -- so what a registry contains is always the answer
to \"who put it there?\"."
  (%make-mode-registry '()))

;; The registry REGISTRY, or a refusal naming PROCEDURE: every procedure below that
;; takes a registry checks it first, because a registry-shaped mistake should be
;; one sentence and not a record error from three frames down.
(define (check-registry procedure registry)
  (unless (%mode-registry? registry)
    (refuse procedure "the mode registry given to ~a is ~s" procedure registry))
  registry)

(define* (define-mode registry name documentation
                      #:key (keymap #f)
                      (priority 0)
                      (events '())
                      (capabilities '())
                      (intercept '())
                      (content '())
                      (hints '())
                      (enable #f)
                      (disable #f))
  "Define a mode in @var{registry} and return it.

This is what a mode's file calls.  The arguments are exactly @code{make-mode}'s,
with @var{registry} first and @var{name} and @var{documentation} positional, so a
file reads like a definition:

@example
(define-mode (session-modes session) 'blocklist
  \"Block network requests matching RULES.\"
  #:keymap keys
  #:priority 20
  #:events '(view.load-changed)
  #:capabilities '(network)
  #:intercept (list (list (cons \"action\" \"block\")
                          (cons \"pattern\" \"ads.example.com\"))))
@end example

A name that is already defined is refused: a registry that held both would make
`M-x' enable one and a report name the other, and the difference would depend on
which file was loaded last.  A file cannot redefine a name in place yet; M3-05's
reload will replace the registry rather than edit it."
  (check-registry 'define-mode registry)
  (when (mode-registry-ref registry name)
    (refuse 'define-mode "the mode ~s is already defined" name))
  (let ((mode (make-mode name documentation
                         #:keymap keymap
                         #:priority priority
                         #:events events
                         #:capabilities capabilities
                         #:intercept intercept
                         #:content content
                         #:hints hints
                         #:enable enable
                         #:disable disable)))
    (%set-mode-registry-entries! registry
                                 (cons (cons name mode)
                                       (%mode-registry-entries registry)))
    mode))

(define (mode-registry-ref registry name)
  "Return the mode @var{registry} holds under @var{name}, or @code{#f}.

The lookup is by name, which is the whole of a mode's public identity: a mode file
defines it, `enable-mode' names it, and a buffer records it.  @code{#f} means no
such mode -- an empty answer a completion can use and a caller can turn into a
refusal that lists the names it does have."
  (check-registry 'mode-registry-ref registry)
  (let ((entry (and (symbol? name) (assq name (%mode-registry-entries registry)))))
    (and entry (cdr entry))))

(define (mode-registry-modes registry)
  "Return every mode @var{registry} holds, in the order they were defined.

The order is the one the definitions happened in and not the order the alist keeps
them (newest first): it is the order a mode file was loaded in, which is what a
report reads and what completion lists before a user types.  The result is a fresh
list, so a caller may sort or filter it without changing the registry."
  (check-registry 'mode-registry-modes registry)
  (reverse (map cdr (%mode-registry-entries registry))))

(define (mode-registry-snapshot registry)
  "Return a snapshot of @var{registry}'s entries for a failed-file rollback.

This is internal machinery for loading a user mode file atomically: a snapshot is
restored when a later form in the file raises, so a failed file leaves no mode
definition behind.  A caller does not edit it."
  (check-registry 'mode-registry-snapshot registry)
  (append (%mode-registry-entries registry) '()))

(define (restore-mode-registry! registry snapshot)
  "Restore @var{registry}'s entries from @var{snapshot} and return it."
  (check-registry 'restore-mode-registry! registry)
  (%set-mode-registry-entries! registry (append snapshot '()))
  registry)

;; ====== Composing the keymaps ======

;; A binding is `(sequence command owner)`: the canonical sequence, the command
;; name a snapshot would carry, and the layer that owns it -- a mode's name or the
;; base scheme's.  It is a list and not a record because it is an intermediate
;; value: composition builds the final keymap from it and drops it.
(define (binding-sequence binding) (car binding))
(define (binding-command binding) (cadr binding))
(define (binding-owner binding) (caddr binding))

;; Whether LEFT is a strict prefix of RIGHT, both canonical strings: `"C-x"` is a
;; strict prefix of `"C-x C-f"`, and neither is of `"C-x C-f"` itself.  The host's
;; prefix state machine reads exactly this relation (the key routing), which is why the
;; composed map may not hold both.
(define (strict-prefix? left right)
  (let ((short (parse-key-sequence left))
        (long (parse-key-sequence right)))
    (and (< (length short) (length long))
      (equal? short (take long (length short))))))

;; Whether two sequences stand in a prefix relation in either direction.
(define (prefix-related? left right)
  (or (strict-prefix? left right) (strict-prefix? right left)))

;; One layer's binding laid over the state, answering the new state.  The state is
;; `(bindings passthroughs conflicts)` and every element is a plain list.
;;
;; One layer is laid over the state in a single pass: a binding of the same
;; sequence replaces the lower one (a conflict only when the command differs),
;; every lower binding it stands in a prefix relation with is dropped (the
;; snapshot could not hold both), and a chord the lower layer gave to the page
;; stops being a passthrough, because the browser now claims it.  Conflicts are
;; pushed in front here, newest first; `compose-modes' reverses the accumulated
;; list, so the report reads lowest layer pair first.
(define (bind-in-layer state sequence command owner)
  (let* ((bindings (car state))
         (passthroughs (cadr state))
         (clashing (filter (lambda (binding)
                             (prefix-related? (binding-sequence binding) sequence))
                           bindings))
         (same (find (lambda (binding)
                       (equal? (binding-sequence binding) sequence))
                     bindings))
         (page (assoc sequence passthroughs))
         (conflicts
          (append (if page
                    (list (list sequence owner (cdr page) 'browser))
                    '())
                  (if (and same (not (eq? (binding-command same) command)))
                    (list (list sequence owner (binding-owner same) 'binding))
                    '())
                  (map (lambda (binding)
                         (list (binding-sequence binding)
                               owner
                               (binding-owner binding)
                               'prefix))
                       clashing)
                  (caddr state)))
         (remaining (remove (lambda (binding)
                              (or (prefix-related? (binding-sequence binding) sequence)
                                (equal? (binding-sequence binding) sequence)))
                            bindings)))
    (list (cons (list sequence command owner) remaining)
          (alist-delete sequence passthroughs)
          conflicts)))

;; One layer's passthrough chord laid over the state.  A higher layer that gives a
;; chord to the page takes it from a lower layer's binding -- a mode may mean to
;; stop the browser from eating a page's key -- and the conflict says so.  Two
;; layers that pass the same chord through agree, so only the owner moves.
(define (pass-in-layer state chord owner)
  (let* ((bindings (car state))
         (passthroughs (cadr state))
         (conflicts (caddr state))
         (bound (find (lambda (binding)
                        (equal? (binding-sequence binding) chord))
                      bindings)))
    (if bound
      (list (remove (lambda (binding)
                      (equal? (binding-sequence binding) chord))
                    bindings)
            (acons chord owner (alist-delete chord passthroughs))
            (cons (list chord owner (binding-owner bound) 'page) conflicts))
      (list bindings
            (acons chord owner (alist-delete chord passthroughs))
            conflicts))))

;; The modes in composition order: priority ascending, and the earlier-enabled
;; first among equal priorities, so the later-enabled is laid over it and wins.
;; The original position is the tie-break, which makes the order independent of
;; the sort's own stability.
(define (ordered-modes modes)
  (map car
       (sort (map cons modes (iota (length modes)))
             (lambda (left right)
               (let ((left-priority (mode-priority (car left)))
                     (right-priority (mode-priority (car right))))
                 (if (= left-priority right-priority)
                   (< (cdr left) (cdr right))
                   (< left-priority right-priority)))))))

;; Lay every layer over the state, lowest first.  A layer is `(name . keymap)`.
(define (compose-layers layers)
  (fold (lambda (layer state)
          (let* ((name (car layer))
                 (keymap (cdr layer))
                 (state
                  (fold (lambda (entry state)
                          (bind-in-layer state (car entry) (cdr entry) name))
                        state
                        (keymap-bindings keymap))))
            (fold (lambda (chord state) (pass-in-layer state chord name))
                  state
                  (keymap-passthrough keymap))))
        (list '() '() '())
        layers))

;; A composition: the keymap the buffer's keys route with, and the conflicts that
;; building it resolved.  The conflicts are plain lists --
;; `(sequence winner loser kind)` -- because they are a report a user reads and a
;; test spells, not a value with behaviour; the four kinds are documented on
;; `compose-modes'.
(define-record-type <composition>
  (%make-composition keymap conflicts)
  %composition?
  (keymap %composition-keymap)
  (conflicts %composition-conflicts))

(define (compose-modes base modes)
  "Compose @var{base} and the enabled @var{modes} into one keymap, and return it.

@var{base} is the session's key scheme's keymap -- the lowest layer -- and
@var{modes} is the enabled modes of one buffer, in the order they were enabled.
The result is a `composition': the keymap `composition-keymap' reads, and the
disagreements `composition-conflicts' reads, which is what makes priority a rule
a person can inspect instead of a guess.

The layers are laid down from lowest precedence to highest: @var{base} first, then
the modes by ascending priority, with the later-enabled of two equal priorities
last, because the person who enabled it last asked for it now.  A higher layer's
binding replaces a lower one for the same sequence, drops a lower binding it stands
in a prefix relation with (the host routes one sequence at a time, so the snapshot
could not hold both), and takes a chord back from a layer that gave it to the page.
A higher layer's passthrough does the same in the other direction: it gives the
page a chord a lower layer bound.  Two layers that agree -- the same command for
the same key, or both passing it through -- are not a conflict.

A conflict is the list @code{(sequence winner loser kind)}, where @var{winner} and
@var{loser} are layer names (a mode's name, or the base keymap's name) and
@var{kind} is one of:

- @code{binding}: the winner bound the sequence to a different command;
- @code{prefix}: the winner's binding dropped the loser's, because one sequence is
  a strict prefix of the other;
- @code{browser}: the winner's binding took a chord the loser gave to the page;
- @code{page}: the winner's passthrough gave the page a chord the loser bound.

The conflicts are in the order they arose, which is the order of the layers: the
first entry names the lowest pair of layers that disagreed.

@example
(composition-conflicts (compose-modes (key-scheme 'emacs) (list dark reader)))
@result{} ((\"C-x d\" dark reader binding))
@end example"
  (unless (keymap? base)
    (refuse 'compose-modes "the base of a composition is a keymap, not ~s" base))
  (for-each (lambda (mode)
              (unless (mode? mode)
                (refuse 'compose-modes "~s is not a mode" mode)))
            modes)
  (let* ((layers (cons (cons (keymap-name base) base)
                       (filter-map (lambda (mode)
                                     (let ((keymap (mode-keymap mode)))
                                       (and keymap (cons (mode-name mode) keymap))))
                                   (ordered-modes modes))))
         (state (compose-layers layers))
         (bindings (reverse (car state)))
         (passthroughs (reverse (cadr state)))
         (conflicts (reverse (caddr state)))
         (keymap (make-keymap 'effective)))
    ;; The state holds no prefix relations and no overlapping passthroughs any
    ;; more, so the two loops below cannot be refused; building the map last keeps
    ;; that guarantee in one place instead of in every layer.
    (for-each (lambda (binding)
                (define-key keymap
                  (binding-sequence binding)
                  (binding-command binding)))
              bindings)
    (for-each (lambda (entry)
                (define-passthrough keymap (car entry)))
              passthroughs)
    (%make-composition keymap conflicts)))

(define (composition? value)
  "Return @code{#t} when @var{value} is a mode composition.

A composition is what @code{compose-modes} returns: the keymap a buffer's keys
route with and the conflicts that building it resolved."
  (%composition? value))

(define (composition-keymap composition)
  "Return @var{composition}'s keymap, as the one map the host would route.

It is a fresh keymap named @code{effective}, built from the winning bindings and
passthroughs, with no prefix relations left in it; `keymap-ref', `keymap-snapshot'
and `describe-key' read it like any other map."
  (%composition-keymap composition))

(define (composition-conflicts composition)
  "Return @var{composition}'s conflicts, as @code{(sequence winner loser kind)} lists.

An empty list means every layer agreed.  The kinds and their meanings are on
`compose-modes'; the order is the order they arose, the first entry naming the
lowest pair of layers that disagreed, and it is a fresh list so a caller may sort
or print it."
  (%composition-conflicts composition))

;; ====== The description a user reads ======

;; The label a conflict prints for a layer: a mode's name with its priority, or
;; the base scheme by name, because the base is not a mode and has no priority.
(define (layer-label name modes)
  (let ((mode (find (lambda (candidate)
                      (eq? (mode-name candidate) name))
                    modes)))
    (if mode
      (format #f "~a (priority ~a)" name (mode-priority mode))
      (format #f "the ~a scheme" name))))

;; The sentence a conflict's kind gives it.  Each one names what the winner did,
;; because that is the thing a person has to decide whether they want.
(define (conflict-sentence conflict modes)
  (let ((sequence (car conflict))
        (winner (cadr conflict))
        (loser (caddr conflict))
        (kind (cadddr conflict)))
    (format #f "  ~a: ~a over ~a~a.~%"
            sequence
            (layer-label winner modes)
            (layer-label loser modes)
            (case kind
              [(binding) " (a different command)"]
              [(prefix) " (one is a prefix of the other)"]
              [(browser) " (the higher layer takes it from the page)"]
              [(page) " (the key goes to the page)"]
              [else ""]))))

;; The keys a mode claims, sorted by sequence, as one line: `C-x b' for a mode
;; that binds anything, or a sentence saying it binds nothing.
(define (mode-keys-line mode)
  (let* ((keymap (mode-keymap mode))
         (bindings (if keymap (keymap-bindings keymap) '()))
         (passthroughs (if keymap (keymap-passthrough keymap) '())))
    (if (and (null? bindings) (null? passthroughs))
      "  Keys: none.\n"
      (string-append
       "  Keys: "
       (string-join
        (append (map (lambda (entry)
                       (format #f "~a runs ~a" (car entry) (cdr entry)))
                     bindings)
                (map (lambda (chord)
                       (format #f "~a goes to the page" chord))
                     passthroughs))
        ", ")
       ".\n"))))

;; A rule source is a count without calling a producer: a declared list says how
;; many rules it holds, and a producer says that it answers at compile time.
;; `describe-mode' runs on the command path and must not compile the policy.
(define (rule-source-line label source)
  (cond
    [(not source) (format #f "  ~a: none.~%" label)]
    [(procedure? source) (format #f "  ~a: compiled when the policy is.~%" label)]
    [else (format #f "  ~a: ~a.~%" label (length source))]))

;; The capabilities a person has granted this mode, as a sentence, or #f when the
;; mode declares none (M7-06, R-3).  A grant is the session's, so it arrives with
;; the description rather than living on the mode: the same mode is granted on one
;; session and not on another.
(define (granted-line mode grants)
  (let ((granted (let ((row (assq (mode-name mode) grants)))
                   (and row (cdr row)))))
    (and (pair? granted)
      (format #f "  Granted capabilities: ~a.~%"
              (string-join (map symbol->string granted) ", ")))))

;; One mode's paragraph: the name and priority, the documentation, what it
;; declares, what it has been granted and the keys it claims.
(define* (mode-paragraph mode #:key (grants '()))
  (string-append
   (format #f "~a (priority ~a)~%" (mode-name mode) (mode-priority mode))
   "  " (mode-documentation mode) "\n"
   (format #f "  Declares events: ~a.~%"
           (if (null? (mode-events mode))
             "none"
             (string-join (map symbol->string (mode-events mode)) ", ")))
   (format #f "  Declares capabilities: ~a.~%"
           (if (null? (mode-capabilities mode))
             "none"
             (string-join (map symbol->string (mode-capabilities mode)) ", ")))
   (or (granted-line mode grants) "")
   (rule-source-line "Intercept rules" (mode-intercept mode))
   (rule-source-line "Content rules" (mode-content mode))
   (rule-source-line "Hint rules" (mode-hints mode))
   (mode-keys-line mode)
   "\n"))

(define* (describe-modes base modes #:key (grants '()))
  "Return a description of @var{modes} and the keymap they compose with @var{base}.

This is what the @code{describe-mode} command prints.  The first line counts the
modes and the conflicts, then each mode gets a paragraph -- its name and priority,
its documentation, the events and capabilities it declares, the capabilities a
person has granted it (@var{grants}, the session's alist of mode name to granted
capabilities; a mode the session has granted nothing prints no granted line) and
the keys it claims -- and, when two layers disagreed, a final section lists every
conflict in the order it arose, naming which layer won and which lost.  The
conflicts are computed by `compose-modes', so the report and the keymap cannot
disagree about what happened.

An empty @var{modes} list answers the first line and nothing else: a buffer with
no modes is a fact worth stating, not an error.

@example
(describe-modes (key-scheme 'emacs) (list dark))
@print{} 1 mode is enabled, and 0 key conflicts are reported.
@end example"
  (unless (keymap? base)
    (refuse 'describe-modes "the base of a description is a keymap, not ~s" base))
  (let* ((conflicts (composition-conflicts (compose-modes base modes)))
         (count (length modes))
         (conflict-count (length conflicts)))
    (with-output-to-string
      (lambda ()
        (format #t "~a mode~a enabled, and ~a key conflict~a reported.~%~%"
                count
                (if (= count 1) " is" "s are")
                conflict-count
                (if (= conflict-count 1) " is" "s are"))
        (for-each (lambda (mode) (display (mode-paragraph mode #:grants grants)))
                  modes)
        (when (pair? conflicts)
          (display "Conflicts (the higher priority wins):\n")
          (for-each (lambda (conflict)
                      (display (conflict-sentence conflict modes)))
                    conflicts))))))
