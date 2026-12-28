;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The policy bundle: what the core compiles for the host to execute, as one
;; value (README.md the object model and compiled policy; task M3-06).
;;
;; Compiled policy gives the bundle eight sections -- keys, events, prompt,
;; intercept, chrome, content, capabilities and downloads -- and says the core compiles
;; them from commands, modes, hooks, keymaps, prompt sources, intercept rules,
;; chrome rows and content scripts, sends the bundle on load, mode change and
;; reload, and prints it with `--dump-policy'.  This module is the value that
;; table describes.  It is data: no procedure here draws, reads a socket, opens
;; a file or names a toolkit.
;;
;; *Why one bundle and not seven sends.*  Each section is compiled from a
;; different layer -- keys from the composed keymap, events from the protocol and
;; the enabled modes' declarations, chrome from the faces the core owns -- but
;; they answer one question: what may the host do without asking the core?  One
;; versioned value makes "did the policy change?" one comparison and a reload's
;; report one answer.
;;
;; *What is in a section today.*  The core's compiled values, not planned ones.
;; `keys` is `keymap-snapshot`'s six fields; `events` is the protocol's
;; host-to-core names plus every event an enabled mode declared; `prompt` is the
;; open prompt's descriptor or #f; `intercept` and `content` are the focused
;; buffer's enabled modes' request rules and stylesheets (M3-08), and `chrome` is
;; the theme's.  A section with a placeholder would be a bundle that promises
;; what the host cannot execute.
;;
;; *Shape.*  Every section is wire-ready: an alist with string keys becomes a
;; JSON object, a vector becomes an array, and a value the encoder cannot spell
;; (a symbol, a record, a procedure) is refused by `make-policy` by name.  The
;; constructor validates instead of trusting, because a bundle with a Scheme
;; object in it would fail inside the host's decoder, where the sentence is
;; nobody's to read.
;;
;; Nothing here names an OS, a path, an environment variable or a toolkit, and
;; nothing here opens a socket (invariant 12).

(define-module (anansi policy)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:use-module (anansi mode)
  #:export (policy-version
            policy-forwarded-events
            policy-declared-capabilities
            make-policy
            policy?
            policy-keys
            policy-events
            policy-prompt
            policy-intercept
            policy-chrome
            policy-content
            policy-capabilities
            policy-downloads
            policy-sections
            policy-section
            policy->alist
            policy-diff
            policy-changed?
            policy-report))

;; ====== Refusing, not guessing ======

;; Raise a `policy-error' naming the refusing procedure, the sentence a person
;; reads and the value it talks about.  The key is the bundle layer's own, so a
;; caller can catch a bad section without catching a mode's or a session's
;; refusal.
(define (refuse procedure message . arguments)
  (apply scm-error 'policy-error procedure message arguments (list #f)))

;; ====== The sections, in the spec's order ======

;; The eight sections of compiled policy's table, in the order a dump prints them.
;; A diff walks this list, so the order is also the order a report names changes
;; in, and it is what keeps two reports of the same change identical text.
(define %sections
  '(keys events prompt intercept chrome content capabilities downloads))

;; The bundle's version.  The schema will validate against this number once the
;; host's decoder lands (M3-06's remaining wire); a core and a host that disagree
;; about what a section means need a number to say so with.
(define %policy-version 2)

(define (policy-version)
  "Return the policy bundle's version: a whole number, 1 today."
  %policy-version)

;; ====== What the forwarding set is, and what a mode can add ======

;; The protocol's host-to-core events, sorted.  They are the events the host
;; forwards to the core no matter what is loaded: a command, a prompt keystroke,
;; the permission request and the view reports the protocol gives the core.  The
;; list is written here rather than read from a socket because the bundle is
;; compiled before a host exists and must not depend on one.
(define %forwarded-events
  '("command"
    "prompt.input"
    "view.context-menu"
    "view.crashed"
    "view.find-changed"
    "view.load-changed"
    "view.new-tab-request"
    "view.permission-request"
    "view.title-changed"
    "view.url-changed"))

;; A sorted, duplicate-free list of strings as the vector the wire carries.  A
;; set is a vector because a JSON array is what a host iterates, and sorting is
;; what makes two equal bundles equal byte for byte.
(define (string-set entries)
  (list->vector (sort (delete-duplicates entries string=?) string<?)))

(define (policy-forwarded-events modes)
  "Return the event names the host forwards, as a sorted vector of strings.

The result is the protocol's host-to-core set.  The enabled @var{modes}'
`#:events' declarations are checked against it: a mode may only name an event
the protocol forwards, because a name the host has no route for would be a
promise this section cannot keep.  A declaration does not grow the set today --
the ten are the whole forwarding vocabulary -- and it can never shrink it: a
mode that quietly stopped a report would be a browser where another mode's hook
never fires."
  (unless (and (list? modes) (every mode? modes))
    (refuse 'policy-forwarded-events
            "the events are compiled from modes, not ~s"
            modes))
  (for-each
   (lambda (mode)
     (for-each
      (lambda (event)
        (unless (member (symbol->string event) %forwarded-events)
          (refuse 'policy-forwarded-events
                  (string-append
                   "the mode ~s declares ~s, which is not an event the host forwards; "
                   "the forwarded events are ~s")
                  (mode-name mode)
                  event
                  %forwarded-events)))
      (mode-events mode)))
   modes)
  (string-set %forwarded-events))

(define (policy-declared-capabilities modes)
  "Return the capabilities the enabled @var{modes} declared, as a sorted vector.

The names are the platform's vocabulary (`network', `filesystem', `clipboard',
...; the testing and CI chapter), carried as strings because the bundle is data the host reads
and not Scheme it evaluates."
  (unless (and (list? modes) (every mode? modes))
    (refuse 'policy-declared-capabilities
            "the capabilities are compiled from modes, not ~s"
            modes))
  (string-set (map symbol->string (append-map mode-capabilities modes))))

;; ====== Checking a section is wire-ready ======

;; A list of non-empty strings.  The empty string is refused for the reason the
;; documentation rule refuses it elsewhere: it is a name that names nothing.
(define (string-list? value)
  (and (list? value)
    (every (lambda (entry)
             (and (string? entry) (not (string-null? entry))))
           value)))

(define (string-vector? value)
  (and (vector? value) (string-list? (vector->list value))))

;; The keymap snapshot's bindings: a string sequence and a string command name,
;; one pair per binding.
(define (binding-alist? value)
  (and (list? value)
    (every (lambda (entry)
             (and (pair? entry)
               (string? (car entry))
               (string? (cdr entry))))
           value)))

;; `keymap-snapshot''s six fields, in its fixed order.  An `insert' or
;; `passthrough' snapshot is allowed to be empty, because those modes give every
;; chord but the leader to the page.
(define (which-key-settings? value)
  (and (list? value)
    (every pair? value)
    (equal? (map car value)
            '("enabled" "delay-ms" "max-chars" "max-rows" "max-lines"))
    (boolean? (assoc-ref value "enabled"))
    (exact-integer? (assoc-ref value "delay-ms"))
    (<= 0 (assoc-ref value "delay-ms") 5000)
    (exact-integer? (assoc-ref value "max-chars"))
    (<= 8 (assoc-ref value "max-chars") 200)
    (exact-integer? (assoc-ref value "max-rows"))
    (<= 1 (assoc-ref value "max-rows") 64)
    (exact-integer? (assoc-ref value "max-lines"))
    (<= 1 (assoc-ref value "max-lines") 64)))

(define (key-snapshot? value)
  (and (list? value)
    (every pair? value)
    (equal? (map car value)
            '("mode" "bindings" "prefixes" "passthrough" "leader"
              "which-key"))
    (member (assoc-ref value "mode") '("insert" "normal" "passthrough"))
    (binding-alist? (assoc-ref value "bindings"))
    (string-vector? (assoc-ref value "prefixes"))
    (string-vector? (assoc-ref value "passthrough"))
    (string? (assoc-ref value "leader"))
    (which-key-settings? (assoc-ref value "which-key"))))

(define (prompt-descriptor? value)
  (and (list? value)
    (every pair? value)
    (equal? (map car value) '("title" "input" "selected"))
    (string? (assoc-ref value "title"))
    (string? (assoc-ref value "input"))
    (exact-integer? (assoc-ref value "selected"))))

;; A vector of rule descriptors: each an alist the encoder writes as an object.
;; A vector of symbols would be a rule nobody wrote, and `(json)' would stringify
;; it silently -- a wrong bundle that looks valid.
(define (rule-vector? value)
  (and (vector? value) (every pair? (vector->list value))))

(define (chrome? value)
  (and (list? value)
    (every pair? value)
    (equal? (map car value) '("theme" "light" "dark"))
    (member (assoc-ref value "theme") '("light" "dark" "system"))
    (string? (assoc-ref value "light"))
    (string? (assoc-ref value "dark"))))

;; The downloads section: the one table the host used to keep a copy of.  It is
;; the extension list `(anansi download)' refuses to open, as the names the host
;; compares a finished download's last extension against (ADR-095).
(define (downloads? value)
  (and (list? value)
    (every pair? value)
    (equal? (map car value) '("unsafe-extensions"))
    (string-vector? (assoc-ref value "unsafe-extensions"))))

;; ====== The record ======

(define-record-type <policy>
  (%make-policy version keys events prompt intercept chrome content capabilities
                downloads)
  %policy?
  (version %policy-version-field)
  (keys %policy-keys)
  (events %policy-events)
  (prompt %policy-prompt)
  (intercept %policy-intercept)
  (chrome %policy-chrome)
  (content %policy-content)
  (capabilities %policy-capabilities)
  (downloads %policy-downloads))

(define (policy? value)
  "Return @code{#t} when @var{value} is a compiled policy bundle."
  (%policy? value))

(define* (make-policy #:key keys (events '#()) (prompt #f) (intercept '#())
                      chrome (content '#()) (capabilities '#())
                      (downloads '((unsafe-extensions . #()))))
  "Return a policy bundle with the sections the caller compiled.

@var{keys} is the six-field keymap snapshot `keymap.changed' already carries;
@var{events} a vector of event names; @var{prompt} the open prompt's descriptor
(a title, its input and the selected row's index) or @code{#f}; @var{intercept}
and @var{content} are vectors, empty until a mode compiles a rule; @var{chrome}
is the theme and both stylesheets; @var{capabilities} a vector of the names
the enabled modes declared; and @var{downloads} the extension list the host
refuses to open a finished download with, as @code{(unsafe-extensions . #(...))}.

Every section is checked, and a section that is not wire-ready is refused by
name: a bundle with a symbol or a procedure in it would fail where nobody can
read the sentence."
  (unless (key-snapshot? keys)
    (refuse 'make-policy "a bundle's keys are a keymap snapshot, not ~s" keys))
  (unless (string-vector? events)
    (refuse 'make-policy "a bundle's events are a vector of names, not ~s" events))
  (unless (or (not prompt) (prompt-descriptor? prompt))
    (refuse 'make-policy
            "a bundle's prompt is a descriptor or #f, not ~s"
            prompt))
  (unless (rule-vector? intercept)
    (refuse 'make-policy
            "a bundle's intercept rules are a vector of rules, not ~s"
            intercept))
  (unless (chrome? chrome)
    (refuse 'make-policy
            "a bundle's chrome is a theme and two stylesheets, not ~s"
            chrome))
  (unless (rule-vector? content)
    (refuse 'make-policy
            "a bundle's content scripts are a vector of scripts, not ~s"
            content))
  (unless (string-vector? capabilities)
    (refuse 'make-policy
            "a bundle's capabilities are a vector of names, not ~s"
            capabilities))
  (unless (downloads? downloads)
    (refuse 'make-policy
            "a bundle's downloads are the unsafe extension list, not ~s"
            downloads))
  (%make-policy %policy-version keys events prompt intercept chrome content
                capabilities downloads))

;; Every accessor checks its argument for the reason the face module's do: a
;; record error three frames down is not the sentence a caller can act on.
(define (policy-keys policy)
  "Return the keymap snapshot the bundle's keys section carries."
  (unless (policy? policy)
    (refuse 'policy-keys "keys are asked of a policy, not ~s" policy))
  (%policy-keys policy))

(define (policy-events policy)
  "Return the event names the bundle forwards, as a vector of strings."
  (unless (policy? policy)
    (refuse 'policy-events "events are asked of a policy, not ~s" policy))
  (%policy-events policy))

(define (policy-prompt policy)
  "Return the open prompt's descriptor the bundle carries, or @code{#f}."
  (unless (policy? policy)
    (refuse 'policy-prompt "a prompt is asked of a policy, not ~s" policy))
  (%policy-prompt policy))

(define (policy-intercept policy)
  "Return the intercept rules the bundle carries, as a vector."
  (unless (policy? policy)
    (refuse 'policy-intercept "rules are asked of a policy, not ~s" policy))
  (%policy-intercept policy))

(define (policy-chrome policy)
  "Return the bundle's chrome section: the theme and both stylesheets."
  (unless (policy? policy)
    (refuse 'policy-chrome "a chrome is asked of a policy, not ~s" policy))
  (%policy-chrome policy))

(define (policy-content policy)
  "Return the content scripts the bundle carries, as a vector."
  (unless (policy? policy)
    (refuse 'policy-content "content is asked of a policy, not ~s" policy))
  (%policy-content policy))

(define (policy-capabilities policy)
  "Return the capability names the bundle carries, as a vector of strings."
  (unless (policy? policy)
    (refuse 'policy-capabilities "capabilities are asked of a policy, not ~s" policy))
  (%policy-capabilities policy))

(define (policy-downloads policy)
  "Return the bundle's downloads section: the extensions the host never opens.

The list is @code{(unsafe-extensions . #(...))}, compiled from `(anansi
download)'.  It is the core's rule travelling to the host so the host needs no
copy of its own (ADR-095)."
  (unless (policy? policy)
    (refuse 'policy-downloads "downloads are asked of a policy, not ~s" policy))
  (%policy-downloads policy))

(define (policy-sections)
  "Return the bundle's section names, in the order a dump prints them."
  %sections)

(define (policy-section policy name)
  "Return @var{policy}'s section @var{name}, which is one of `policy-sections'."
  (unless (policy? policy)
    (refuse 'policy-section "a section is asked of a policy, not ~s" policy))
  (case name
    [(keys) (policy-keys policy)]
    [(events) (policy-events policy)]
    [(prompt) (policy-prompt policy)]
    [(intercept) (policy-intercept policy)]
    [(chrome) (policy-chrome policy)]
    [(content) (policy-content policy)]
    [(capabilities) (policy-capabilities policy)]
    [(downloads) (policy-downloads policy)]
    [else
      (refuse 'policy-section
              "~s is not a policy section; the sections are ~s"
              name
              %sections)]))

;; ====== A bundle as data, and what changed between two ======

(define (policy->alist policy)
  "Return @var{policy} as the alist the JSON encoder writes.

The version comes first, then the eight sections in the spec's order, so a dump
of the same bundle is the same text twice.  Every value is already wire-ready;
`make-policy' is what keeps that true."
  (unless (policy? policy)
    (refuse 'policy->alist "a bundle is asked for, not ~s" policy))
  (list (cons "version" (%policy-version-field policy))
        (cons "keys" (policy-keys policy))
        (cons "events" (policy-events policy))
        (cons "prompt" (policy-prompt policy))
        (cons "intercept" (policy-intercept policy))
        (cons "chrome" (policy-chrome policy))
        (cons "content" (policy-content policy))
        (cons "capabilities" (policy-capabilities policy))
        (cons "downloads" (policy-downloads policy))))

(define (policy-diff before after)
  "Return the sections that differ between @var{before} and @var{after}.

The result is a list of section names in the spec's order, empty when the two
bundles are equal.  A section is compared with `equal?', because every section
is plain data by construction; a change that compares equal is a change the
encoder would write the same, and the host could not see it either."
  (unless (and (policy? before) (policy? after))
    (refuse 'policy-diff
            "a diff is asked of two policies, not ~s and ~s"
            before
            after))
  (filter (lambda (name)
            (not (equal? (policy-section before name)
                         (policy-section after name))))
          %sections))

(define (policy-changed? before after)
  "Return @code{#t} when @var{before} and @var{after} are different bundles."
  (not (null? (policy-diff before after))))

(define (count-phrase count noun)
  (if (zero? count)
    (format #f "no ~as" noun)
    (format #f "~a ~as" count noun)))

(define (policy-report policy)
  "Return @var{policy} as one line per section, for the echo area.

It is the readable half of `--dump-policy': the same sections the host would
execute, with counts where the full value would be thousands of characters
(the stylesheets), so a person can see what a reload or a mode changed without
the whole bundle scrolling past.  The script `scripts/policy-bundle.scm' prints
the JSON for a reader who wants all of it."
  (unless (policy? policy)
    (refuse 'policy-report "a report is asked of a policy, not ~s" policy))
  (let* ((keys (policy-keys policy))
         (events (policy-events policy))
         (prompt (policy-prompt policy))
         (intercept (policy-intercept policy))
         (chrome (policy-chrome policy))
         (content (policy-content policy))
         (capabilities (policy-capabilities policy))
         (downloads (policy-downloads policy)))
    (list
     (format #f "Policy version ~a" (policy-version))
     (format #f "keys: ~a; bindings ~a; prefixes ~a; passthrough ~a"
             (assoc-ref keys "mode")
             (length (assoc-ref keys "bindings"))
             (vector-length (assoc-ref keys "prefixes"))
             (vector-length (assoc-ref keys "passthrough")))
     (if (zero? (vector-length events))
       "events: none"
       (format #f "events: ~a forwarded -- ~a"
               (vector-length events)
               (string-join (vector->list events) ", ")))
     (if prompt
       (format #f "prompt: ~a, input ~a chars, selected ~a"
               (assoc-ref prompt "title")
               (string-length (assoc-ref prompt "input"))
               (assoc-ref prompt "selected"))
       "prompt: none")
     (format #f "intercept: ~a" (count-phrase (vector-length intercept) "rule"))
     (format #f "chrome: theme ~a, light ~a chars, dark ~a chars"
             (assoc-ref chrome "theme")
             (string-length (assoc-ref chrome "light"))
             (string-length (assoc-ref chrome "dark")))
     (format #f "content: ~a" (count-phrase (vector-length content) "script"))
     (format #f "capabilities: ~a"
             (if (zero? (vector-length capabilities))
               "none"
               (string-join (vector->list capabilities) ", ")))
     (format #f "downloads: ~a never opened"
             (count-phrase
              (vector-length (assoc-ref downloads "unsafe-extensions"))
              "extension")))))
