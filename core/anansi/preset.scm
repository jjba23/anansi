;; anansi -- UI presets: named bundles of the chrome's settings
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A preset is a name, a docstring and a short alist of settings: `emacs' is
;; Emacs keys with the Emacs interface and no tab strip, `chrome' is CUA keys
;; with tabs across the top and no key hints, `vi' is modal editing, and the
;; variants add the glass, a vertical strip or a minimal shape to each.  One
;; command (`M-x ui-preset') chooses between them, and one config row
;; (`ui-preset') starts the browser from one.
;;
;; *Why a bundle and not one more row.*  The chrome's shape is spread across a
;; dozen settings -- the key scheme, the interface, the strip's place and width,
;; which-key, the glass -- and a person who wants "the browser way" today has to
;; know six row names to say so.  A preset names that shape once.  It is a *base
;; layer* and not a mode: every row it sets is an ordinary setting, so a preset
;; can be overridden row by row (`ui-preset' plus `strip-position') and nothing
;; about the chrome learns a second way to be configured.
;;
;; *Why it belongs to the session.*  The registry is a value a session owns, as
;; the mode registry and the face registry are: a test builds one with exactly
;; what it defined, no global list outlives the session, and a mode file can add
;; a preset while the session starts (`define-ui-preset' in `install-modes').

(define-module (anansi preset)
  #:declarative? #f
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 format)
  #:use-module ((anansi config)
                #:select (config-check-value))
  #:export (make-ui-preset
            ui-preset?
            ui-preset-name
            ui-preset-documentation
            ui-preset-rows
            ui-preset-rows-text
            make-ui-preset-registry
            ui-preset-registry?
            define-ui-preset
            ui-preset-ref
            ui-preset-list
            ui-preset-names
            ui-preset-registry-snapshot
            restore-ui-preset-registry!
            shipped-ui-preset-registry))

;; ====== Refusing, not guessing ======

;; The key is this layer's own, as the mode, face and prompt layers have theirs,
;; so a caller that catches `preset-error' catches a malformed preset and nothing
;; else.
(define (refuse procedure message . arguments)
  (apply scm-error 'preset-error procedure message arguments (list #f)))

;; ====== The record ======

(define-record-type <ui-preset>
  (%make-ui-preset name documentation rows)
  ui-preset?
  (name %ui-preset-name)
  (documentation %ui-preset-documentation)
  (rows %ui-preset-rows))

;; The registry: a list of presets in definition order, keyed by name.  An alist
;; and not a hash table so that the prompt lists them in the order they were
;; defined -- `emacs', `emacs-glass', `emacs-vertical', `chrome' and the rest
;; for the shipped ten -- which is an order a person reads.
(define-record-type <ui-preset-registry>
  (%make-ui-preset-registry presets)
  %ui-preset-registry?
  (presets %ui-preset-registry-presets %set-ui-preset-registry-presets!))

(define (make-ui-preset-registry)
  "Return an empty UI-preset registry."
  (%make-ui-preset-registry '()))

(define (make-ui-preset name documentation rows)
  "Return a new UI preset called @var{name}, documented by @var{documentation}.

@var{name} is a symbol a person types after `ui-preset', and @var{documentation}
a non-empty string said in the prompt's preview.  @var{rows} is a list of
@code{(setting . value)} pairs, each naming a row of the configuration inventory
and carrying a value that row accepts -- the check is `config-check-value''s, so
a preset that names a setting the table does not have, or a value its row would
refuse, is refused here where its author is looking and not when a person chooses
it.  A preset with no rows is refused too: it would be a name that does nothing."
  (unless (symbol? name)
    (refuse 'make-ui-preset "a preset's name is a symbol, not ~s" name))
  (unless (and (string? documentation) (not (string-null? (string-trim-both documentation))))
    (refuse 'make-ui-preset
            "a preset's documentation is a non-empty string, not ~s"
            documentation))
  (unless (and (list? rows) (pair? rows))
    (refuse 'make-ui-preset
            "a preset's rows are a non-empty list of (setting . value) pairs, not ~s"
            rows))
  ;; A row may be written the way a configuration file writes one: a string
  ;; setting name and a string closed-set value are normalised to the symbol the
  ;; table holds, so the preset's rows are one canonical spelling whatever the
  ;; author typed.
  (let ((checked (map (lambda (entry)
                        (unless (and (pair? entry)
                                  (or (symbol? (car entry))
                                    (string? (car entry))))
                          (refuse 'make-ui-preset
                                  "a preset's row is a (setting . value) pair, not ~s"
                                  entry))
                        (let ((setting (if (string? (car entry))
                                         (string->symbol (car entry))
                                         (car entry))))
                          (cons setting
                                (catch 'config-error
                                       (lambda ()
                                         (config-check-value setting (cdr entry)))
                                       (lambda (key subr message arguments data)
                                         (refuse 'make-ui-preset
                                                 (string-append
                                                  "the preset ~a's row is not a "
                                                  "setting the inventory takes: ~a")
                                                 name
                                                 (apply format #f message
                                                        arguments)))))))
                      rows)))
    (unless (= (length checked)
               (length (delete-duplicates checked
                                          (lambda (left right)
                                            (eq? (car left) (car right))))))
      (refuse 'make-ui-preset "a preset's rows name a setting twice: ~s" checked))
    (%make-ui-preset name documentation checked)))

(define (ui-preset-name preset)
  "Return @var{preset}'s name, as the symbol a person types after `ui-preset'."
  (unless (ui-preset? preset)
    (refuse 'ui-preset-name "a preset is what make-ui-preset answers, not ~s" preset))
  (%ui-preset-name preset))

(define (ui-preset-documentation preset)
  "Return @var{preset}'s documentation, as the sentence a person reads."
  (unless (ui-preset? preset)
    (refuse 'ui-preset-documentation
            "a preset is what make-ui-preset answers, not ~s"
            preset))
  (%ui-preset-documentation preset))

(define (ui-preset-rows preset)
  "Return the @code{(setting . value)} rows @var{preset} sets, in written order."
  (unless (ui-preset? preset)
    (refuse 'ui-preset-rows "a preset is what make-ui-preset answers, not ~s" preset))
  (%ui-preset-rows preset))

(define (ui-preset-rows-text preset)
  "Return @var{preset}'s rows as the one line a prompt row's detail shows.

The line is the settings the preset would set, in the order it wrote them:
@code{key-scheme emacs, interface emacs, strip-position off}.  It is the row's
own data and not a description of what the setting does: the documentations say
what a browser becomes, and this says what changes."
  (string-join
   (map (lambda (entry)
          (format #f "~a ~a" (car entry) (cdr entry)))
        (ui-preset-rows preset))
   ", "))

;; ====== The registry ======

(define (ui-preset-registry? value)
  "Return @code{#t} when @var{value} is a UI-preset registry."
  (%ui-preset-registry? value))

;; Require REGISTRY to be a preset registry, or refuse with PROCEDURE named.
(define (check-registry procedure registry)
  (unless (ui-preset-registry? registry)
    (refuse procedure
            "a preset registry is what make-ui-preset-registry answers, not ~s"
            registry))
  registry)

(define* (define-ui-preset registry name documentation rows)
  "Define (or replace) a UI preset called @var{name} in @var{registry}.

A definition with a name the registry already has replaces that preset in place,
so the prompt's order does not move; a new name is appended.  The answer is the
preset.  This is what a mode file calls to offer a preset of its own, and what
`make-session' calls to install the presets the core ships."
  (check-registry 'define-ui-preset registry)
  (let ((preset (make-ui-preset name documentation rows))
        (rest (%ui-preset-registry-presets registry)))
    (let ((existing (assq name rest)))
      (%set-ui-preset-registry-presets!
       registry
       (if existing
         (map (lambda (entry) (if (eq? (car entry) name) (cons name preset) entry))
              rest)
         (append rest (list (cons name preset))))))
    preset))

(define (ui-preset-ref registry name)
  "Return the preset called @var{name} in @var{registry}, or @code{#f}."
  (check-registry 'ui-preset-ref registry)
  (let ((entry (assq name (%ui-preset-registry-presets registry))))
    (and entry (cdr entry))))

(define (ui-preset-list registry)
  "Return every preset in @var{registry}, in definition order."
  (check-registry 'ui-preset-list registry)
  (map cdr (%ui-preset-registry-presets registry)))

(define (ui-preset-names registry)
  "Return the names of the presets in @var{registry}, in definition order."
  (map ui-preset-name (ui-preset-list registry)))

(define (ui-preset-registry-snapshot registry)
  "Return a snapshot of @var{registry}'s presets for a failed-file rollback.

This is internal machinery for loading a user mode file atomically; a caller does
not edit the snapshot."
  (check-registry 'ui-preset-registry-snapshot registry)
  (append (%ui-preset-registry-presets registry) '()))

(define (restore-ui-preset-registry! registry snapshot)
  "Restore @var{registry}'s presets from @var{snapshot} and return it."
  (check-registry 'restore-ui-preset-registry! registry)
  (%set-ui-preset-registry-presets! registry (append snapshot '()))
  registry)

;; ====== The presets the core ships ======
;;
;; Each row is an ordinary setting, so a person who wants the browser interface
;; with Emacs keys writes `ui-preset emacs' plus `key-scheme emacs' and the
;; explicit row wins.  The rows are the smallest set that makes the shape
;; recognisable: which keys, which interface, where the strip goes, and whether
;; the which-key panel and the glass are on -- the ones a person means when they
;; say "like Emacs" or "like Chrome".
;;
;; The variants multiply the three schemes by the two shapes a person asks for
;; most often: the frosted glass, and the vertical strip down the left.  `minimal'
;; is the shape with neither strip nor hints nor glass, for a person who wants
;; the page and the keys to themselves.  Every variant is a plain bundle of the
;; same inventory rows, so choosing it is as reversible as choosing the base.

(define (shipped-ui-preset-registry)
  "Return a fresh registry holding the presets the core ships.

@code{emacs} is Emacs keys, the Emacs interface (its minibuffer bar and inverse
mode line) and no tab strip; @code{emacs-glass} adds frosted surfaces to that
shape and @code{emacs-vertical} moves its tabs into a strip down the left.
@code{chrome} is CUA keys, tabs across the top and no which-key panel, with
@code{chrome-glass} and @code{chrome-vertical} as its variants.  @code{vi} is
modal editing with the mode word on the mode line and no tab strip, with
@code{vi-glass} and @code{vi-vertical} beside it.  @code{minimal} is CUA keys,
the browser interface and neither strip, hints nor glass.  A session starts with
these and a mode may add more."
  (let ((registry (make-ui-preset-registry)))
    (define-ui-preset registry 'emacs
                      "Emacs-shaped: Emacs keys, a minibuffer bar and no tab strip."
                      '((key-scheme . emacs)
                        (interface . emacs)
                        (strip-position . off)
                        (which-key . #t)
                        (which-key-delay . 600)
                        (frosted-glass . #f)))
    (define-ui-preset registry 'emacs-glass
                      "Emacs-shaped with the glass: Emacs keys and frosted surfaces."
                      '((key-scheme . emacs)
                        (interface . emacs)
                        (strip-position . off)
                        (which-key . #t)
                        (which-key-delay . 600)
                        (frosted-glass . #t)
                        (blur . 12)
                        (chrome-opacity . 85)))
    (define-ui-preset registry 'emacs-vertical
                      "Emacs-shaped with a vertical strip: Emacs keys and tabs down the left."
                      '((key-scheme . emacs)
                        (interface . emacs)
                        (strip-position . left)
                        (strip-width . 20)
                        (which-key . #t)
                        (which-key-delay . 600)
                        (frosted-glass . #f)))
    (define-ui-preset registry 'chrome
                      "Browser-shaped: CUA keys, tabs across the top, no key hints."
                      '((key-scheme . cua)
                        (interface . browser)
                        (strip-position . horizontal)
                        (which-key . #f)
                        (frosted-glass . #f)))
    (define-ui-preset registry 'chrome-glass
                      "Browser-shaped with the glass: CUA keys, tabs on top, frosted surfaces."
                      '((key-scheme . cua)
                        (interface . browser)
                        (strip-position . horizontal)
                        (which-key . #f)
                        (frosted-glass . #t)
                        (blur . 12)
                        (chrome-opacity . 85)))
    (define-ui-preset registry 'chrome-vertical
                      "Browser-shaped with a vertical strip: CUA keys and tabs down the left."
                      '((key-scheme . cua)
                        (interface . browser)
                        (strip-position . left)
                        (strip-width . 20)
                        (which-key . #f)
                        (frosted-glass . #f)))
    (define-ui-preset registry 'vi
                      "Modal: vi keys with the mode word on the mode line, no tab strip."
                      '((key-scheme . vi)
                        (interface . emacs)
                        (strip-position . off)
                        (which-key . #t)
                        (frosted-glass . #f)))
    (define-ui-preset registry 'vi-glass
                      "Modal with the glass: vi keys, the mode word and frosted surfaces."
                      '((key-scheme . vi)
                        (interface . emacs)
                        (strip-position . off)
                        (which-key . #t)
                        (which-key-delay . 600)
                        (frosted-glass . #t)
                        (blur . 12)
                        (chrome-opacity . 85)))
    (define-ui-preset registry 'vi-vertical
                      "Modal with a vertical strip: vi keys and tabs down the left."
                      '((key-scheme . vi)
                        (interface . emacs)
                        (strip-position . left)
                        (strip-width . 20)
                        (which-key . #t)
                        (which-key-delay . 600)
                        (frosted-glass . #f)))
    (define-ui-preset registry 'minimal
                      "Minimal: CUA keys, the browser interface, no strip, no hints, no glass."
                      '((key-scheme . cua)
                        (interface . browser)
                        (strip-position . off)
                        (which-key . #f)
                        (frosted-glass . #f)))
    registry))
