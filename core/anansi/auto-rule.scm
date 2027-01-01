;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Auto-rules: the modes a site turns on (ADR-109).
;;
;; A rule is a pattern and the modes it enables.  The pattern is a host, which
;; matches that host and its subdomains, or a URL prefix, which matches a page
;; whose address starts with it with the scheme written out.  A rule is written
;; as one line -- `"example.com reader dark"` -- because that is what a person
;; types into a prompt and what a configuration row holds as a string.
;;
;; Nothing here knows a session, a buffer or a mode registry.  A rule is parsed,
;; validated and matched against a URL; whether the mode it names exists, and
;; what enabling it means, is the session's business.  That split is what lets a
;; test read every refusal and every match with no browser, no display and no
;; registry, and it is the same split `(anansi hint)' and `(anansi adblock)' make.
;;
;; A bad row is refused where it is read, by name and with a sentence that says
;; what a good row looks like: a pattern that is neither a host nor a URL prefix,
;; a row with no mode, a mode name that is not a name.  A rule that matched
;; nothing would be a policy that silently does nothing, which is worse than a
;; refusal a person can read.
;;
;; Nothing here runs on a frame or an input path (invariant 2), reads a file or
;; names an OS, a path or an environment variable (invariant 12).

(define-module (anansi auto-rule)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:use-module (web uri)
  #:use-module ((anansi failures) #:select (exception-sentence))
  #:export (make-auto-rule
            auto-rule?
            auto-rule-pattern
            auto-rule-modes
            auto-rule-row
            auto-rule-from-row
            auto-rule-host-pattern?
            auto-rule-url-prefix?
            auto-rule-url-host
            auto-rule-matches?
            auto-rule-mode-names
            auto-rules-from-rows))

;; ====== Refusing, not guessing ======

;; Raise an `auto-rule-error' naming the procedure that refused, the sentence a
;; person reads and the values the sentence talks about.  The key is this
;; module's own, so a caller (and a test) can catch a bad rule with
;; `(catch 'auto-rule-error ...)' instead of catching every error in the process.
(define (refuse procedure message . arguments)
  (apply scm-error 'auto-rule-error procedure message arguments (list #f)))

;; The sentence an `auto-rule-error' carries, for a caller that catches one and
;; wants the words rather than the exception: the session turns a bad row into a
;; finding, and two callers must not word the same refusal two ways.
(define (refusal-sentence key arguments)
  (exception-sentence key arguments))

;; ====== The record ======

;; One rule: the pattern it matches on and the modes it enables.  Both are kept
;; as the person wrote them -- the pattern as text, the modes as symbols -- so
;; that a rule reads back as the row it came from and no second vocabulary sits
;; between a configuration file and a prompt row.
(define-record-type <auto-rule>
  (%make-auto-rule pattern modes)
  auto-rule?
  (pattern auto-rule-pattern)
  (modes auto-rule-modes))

;; A pattern with no path and no scheme names a host.  The shape is checked as
;; well as the absence of a slash: a host is letters, digits, dots and hyphens,
;; begins and ends with a letter or a digit and carries at least one letter, so
;; `example.com', `docs.example.com', `127.0.0.1' and `localhost' are hosts and
;; `reader', `...' and `-x-' are not.
(define (host-shaped? text)
  (and (string? text)
    (> (string-length text) 0)
    (any char-alphabetic? (string->list text))
    (let ((first (string-ref text 0))
          (last (string-ref text (- (string-length text) 1))))
      (and (or (char-alphabetic? first) (char-numeric? first))
        (or (char-alphabetic? last) (char-numeric? last))))
    (every (lambda (character)
             (or (char-alphabetic? character)
               (char-numeric? character)
               (char=? character #\.)
               (char=? character #\-)))
           (string->list text))))

(define (auto-rule-host-pattern? pattern)
  "Return @code{#t} when @var{pattern} names a host and its subdomains.

A host pattern is a hostname with no path and no scheme, such as
@code{example.com}, @code{docs.example.com} or @code{localhost}.  It matches
that host and every subdomain of it, which is what makes one rule cover a whole
site.  A pattern that is not host-shaped -- a colon, a slash, or a word with no
letter -- answers @code{#f}, so the reader can name what a good pattern looks
like instead of matching nothing.

@example
(auto-rule-host-pattern? \"example.com\")
@result{} #t
(auto-rule-host-pattern? \"https://example.com/docs\")
@result{} #f
@end example"
  (host-shaped? pattern))

;; A pattern with a scheme is a URL prefix: `https://example.com/docs' matches
;; that page and everything under it.  The scheme is required because a URL the
;; engine reports always has one, so a pattern without one could never be a
;; prefix of an address: refusing it names the mistake while the person is
;; looking at the row they wrote.
(define (auto-rule-url-prefix? pattern)
  "Return @code{#t} when @var{pattern} names a URL prefix.

A URL prefix is an absolute URL written out, such as
@code{https://example.com/docs}, and it matches every page whose address starts
with that text.  A pattern that carries a path but no scheme answers @code{#f}:
an engine reports an absolute address, so a prefix without one would match
nothing, and a refusal that says so is better than a rule that never fires.

@example
(auto-rule-url-prefix? \"https://example.com/docs\")
@result{} #t
(auto-rule-url-prefix? \"example.com/docs\")
@result{} #f
@end example"
  (and (string? pattern)
    (string-contains pattern "://")))

;; A mode name in a row is a name: letters, digits and hyphens, starting with a
;; letter.  The reader stores one as a symbol, and a token that could not be a
;; symbol is refused here rather than becoming one.
(define (mode-name-shaped? text)
  (and (string? text)
    (> (string-length text) 0)
    (char-alphabetic? (string-ref text 0))
    (every (lambda (character)
             (or (char-alphabetic? character)
               (char-numeric? character)
               (char=? character #\-)))
           (string->list text))))

(define* (make-auto-rule #:key pattern modes)
  "Return an auto-rule: @var{pattern} and the @var{modes} it enables.

@var{pattern} is a host, such as @code{example.com}, or an absolute URL prefix,
such as @code{https://example.com/docs}.  @var{modes} is a non-empty list of mode
names, as symbols or as strings.  A pattern that is neither a host nor a URL
prefix and a rule that names no mode are refused by name, because a rule that
can never match or never enables anything is a policy that silently does
nothing.

@example
(auto-rule-pattern (make-auto-rule #:pattern \"example.com\"
                                   #:modes '(reader dark)))
@result{} \"example.com\"
@end example"
  (let ((text (cond
                [(string? pattern) (string-trim-both pattern)]
                [else
                  (refuse 'make-auto-rule
                          "an auto-rule's pattern is a string, not ~s"
                          pattern)])))
    (when (string-null? text)
      (refuse 'make-auto-rule "an auto-rule's pattern is not empty"))
    (unless (or (auto-rule-host-pattern? text) (auto-rule-url-prefix? text))
      (refuse 'make-auto-rule
              (string-append
               "~s is neither a host nor a URL prefix: write a host such as "
               "example.com, which covers its subdomains, or an absolute URL "
               "such as https://example.com/docs")
              text))
    (let* ((names (filter-map (lambda (mode)
                                (cond
                                  [(symbol? mode) mode]
                                  [(string? mode) (string->symbol mode)]
                                  [else
                                    (refuse 'make-auto-rule
                                            "an auto-rule's modes are names, not ~s"
                                            mode)]))
                              (if (list? modes) modes (list modes))))
           (names (delete-duplicates names eq?)))
      (when (null? names)
        (refuse 'make-auto-rule
                "an auto-rule names the modes it enables, and ~s names none"
                text))
      (for-each (lambda (name)
                  (unless (mode-name-shaped? (symbol->string name))
                    (refuse 'make-auto-rule
                            "~s is not a mode name; a mode name is letters, digits and hyphens"
                            name)))
                names)
      (%make-auto-rule text names))))

(define (auto-rule-row rule)
  "Return @var{rule} as the one line a prompt shows and a config row holds.

The line is the pattern, then the mode names, separated by single spaces.  It is
the row `auto-rule-from-row' reads back, so a rule shown in a prompt and the
rule that prompt typed are one text.

@example
(auto-rule-row (make-auto-rule #:pattern \"example.com\" #:modes '(reader)))
@result{} \"example.com reader\"
@end example"
  (unless (auto-rule? rule)
    (refuse 'auto-rule-row "~s is not an auto-rule" rule))
  (string-join (cons (auto-rule-pattern rule)
                     (map symbol->string (auto-rule-modes rule)))
               " "))

(define (auto-rule-from-row text)
  "Read one rule from @var{text}, the line a config row or a prompt holds.

The text is the pattern, then the mode names, separated by whitespace:
@code{\"example.com reader dark\"}.  Anything else -- an empty line, a line with
no mode, a pattern that is neither a host nor a URL prefix -- is refused by name
with the sentence that says what a good row is.

@example
(auto-rule-pattern (auto-rule-from-row \"example.com reader\"))
@result{} \"example.com\"
@end example"
  (unless (string? text)
    (refuse 'auto-rule-from-row "an auto-rule row is a string, not ~s" text))
  (let ((tokens (string-tokenize (string-trim-both text))))
    (cond
      [(null? tokens)
       (refuse 'auto-rule-from-row
               "an auto-rule row is a host or URL prefix and the modes it enables, such as \"example.com reader\"")]
      [(null? (cdr tokens))
       ;; The pattern is checked before the missing mode is reported, so a row
       ;; that is a misspelled host is refused for the host and not for a mode
       ;; it never reached.
       (let ((pattern (car tokens)))
         (unless (or (auto-rule-host-pattern? pattern)
                   (auto-rule-url-prefix? pattern))
           (refuse 'auto-rule-from-row
                   (string-append
                    "~s is neither a host nor a URL prefix: write a host such "
                    "as example.com, which covers its subdomains, or an absolute "
                    "URL such as https://example.com/docs")
                   pattern))
         (refuse 'auto-rule-from-row
                 "the auto-rule row ~s names no mode: a rule is a pattern and at least one mode, such as \"~a reader\""
                 text
                 pattern))]
      [else
        (make-auto-rule #:pattern (car tokens) #:modes (cdr tokens))])))

;; ====== Matching ======

(define (auto-rule-url-host url)
  "Return the host of @var{url}, lower-cased, or @code{#f} when it has none.

The host is read with the same `(web uri)' parser the certificate exceptions and
the password entries use, so a rule and a stored credential agree about what a
site's host is.  A string that is not a URL, and one whose scheme carries no host
such as @code{about:blank}, answer @code{#f}.

@example
(auto-rule-url-host \"https://Example.COM/a\")
@result{} \"example.com\"
@end example"
  (and (string? url)
    (let ((uri (false-if-exception (string->uri url))))
      (and uri
        (let ((host (uri-host uri)))
          (and (string? host)
            (not (string-null? host))
            (string-downcase host)))))))

(define (auto-rule-matches? rule url)
  "Return @code{#t} when @var{rule} applies to @var{url}.

A host pattern matches its own host and every subdomain of it, compared
case-insensitively: @code{example.com} matches @code{https://example.com/} and
@code{https://docs.example.com/}, and never @code{https://notexample.com/}.  A
URL prefix matches as text, so @code{https://example.com/docs} matches
@code{https://example.com/docs/a}.  A URL with no host -- an internal page, a
blank document -- matches no host pattern and is left to the prefixes.

@example
(auto-rule-matches? (auto-rule-from-row \"example.com reader\")
                    \"https://docs.example.com/x\")
@result{} #t
@end example"
  (unless (auto-rule? rule)
    (refuse 'auto-rule-matches? "~s is not an auto-rule" rule))
  (let ((pattern (string-downcase (auto-rule-pattern rule))))
    (cond
      [(auto-rule-host-pattern? (auto-rule-pattern rule))
       (let ((host (auto-rule-url-host url)))
         (and host
           (or (string=? host pattern)
             (string-suffix? (string-append "." pattern) host))))]
      [(auto-rule-url-prefix? (auto-rule-pattern rule))
       (and (string? url) (string-prefix? (auto-rule-pattern rule) url))]
      [else #f])))

;; The mode names every rule of RULES that matches URL asks for, in rule order
;; and with repeats dropped.  This is the question the session asks on every
;; committed load: which modes does this page turn on?
(define (auto-rule-mode-names rules url)
  "Return the mode names the rules matching @var{url} enable, in rule order.

@var{rules} is a list of auto-rules.  Every rule that matches contributes its
modes, in the order the rules and their modes are written, and a mode two rules
both name is answered once.  A URL that matches no rule answers the empty list.
The names are symbols: whether this session has a mode of that name is the
registry's question, asked by whoever enables it.

@example
(auto-rule-mode-names
 (list (auto-rule-from-row \"example.com reader\")
       (auto-rule-from-row \"https://example.com/docs dark\"))
 \"https://example.com/docs\")
@result{} (reader dark)
@end example"
  (delete-duplicates
   (append-map (lambda (rule)
                 (if (auto-rule-matches? rule url)
                   (auto-rule-modes rule)
                   '()))
               rules)
   eq?))

;; ====== A configuration row of rules ======

;; The rules a string-list row holds, and one finding per row that is not a
;; rule.  One bad row does not empty the rest of the row: the rules that read
;; are answered, and each bad row is named with the sentence its refusal carried,
;; so a typo is one line a person can fix in *Messages* rather than a silent
;; policy that never fired.
(define (auto-rules-from-rows rows)
  "Read the rules a configuration row holds, with the findings for bad rows.

@var{rows} is the list of strings the @code{auto-rules} row carries.  Answers two
values: the rules that read, in row order, and a list of finding strings, one per
row that is not a rule -- each the sentence its refusal carried, which names the
row.  A caller that passes something other than a list of strings gets the
findings and no rules, because a row the reader could not have produced is not a
rule.

@example
(call-with-values
  (lambda () (auto-rules-from-rows (list \"example.com reader\" \"nonsense\")))
  (lambda (rules findings) (list (length rules) (length findings))))
@result{} (1 1)
@end example"
  (let loop ((rest (if (list? rows) rows '())) (rules '()) (findings '()))
    (if (null? rest)
      (values (reverse rules) (reverse findings))
      (catch 'auto-rule-error
             (lambda ()
               (loop (cdr rest)
                     (cons (auto-rule-from-row (car rest)) rules)
                     findings))
             (lambda (key . arguments)
               (loop (cdr rest)
                     rules
                     (cons (refusal-sentence key arguments) findings)))))))
