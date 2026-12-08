;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Read and validate the user's config.scm (README.org, Section 4.4; task
;; M3-04).
;;
;; The file is Scheme, but it is not a program with access to the browser: the
;; module it runs in gets `navigisto!' and `navigisto-include' over the language,
;; and no browser or session bindings.  That keeps a configuration mistake a
;; diagnostic instead of a half-started session, and it keeps the file evaluable
;; by a checker that never connects a socket.
;;
;; Unknown settings are findings, not errors: a file written for a newer
;; navigisto still starts an older one, and `--check-config' is where the user
;; learns which rows this build does not know.  A known setting with a bad value
;; is also a finding, and the default is what the session uses.
;;
;; Every default comes from `(config key-specs)'.  This module adds semantics --
;; overlay, normalisation, includes, cycle detection, diagnostics -- but never a
;; second copy of a default.

(define-module (navigisto config)
  #:declarative? #t
  #:use-module (config key-specs)
  #:use-module (ice-9 receive)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:export (config?
            config-explicit
            config-findings
            config-files
            config-value
            config-resolved
            config-ok?
            config-finding?
            config-finding-kind
            config-finding-message
            config-finding-file
            config-finding->string
            config-diagnostics-text
            config-print-text
            config-default-text
            load-config-file
            navigisto!
            navigisto-include))

(define-record-type <finding>
  (make-finding kind message file)
  config-finding?
  (kind config-finding-kind)
  (message config-finding-message)
  (file config-finding-file))

(define-record-type <config>
  (make-config explicit findings files)
  config?
  (explicit config-explicit)
  (findings config-findings)
  (files config-files))

;; One load at a time: the core is single-threaded at start-up, and a reload is
;; a new dynamic extent rather than a second writer.
(define %explicit '())
(define %findings '())
(define %files '())
(define %current-file (make-parameter #f))
(define %include-stack (make-parameter '()))
(define %maximum-include-depth 32)

(define (reset-load!)
  "Forget the previous file's settings, findings and file list."
  (set! %explicit '())
  (set! %findings '())
  (set! %files '()))

(define (add-finding! kind message)
  "Record one diagnostic against the file being read, if any."
  (set! %findings
        (append %findings
                (list (make-finding kind message (%current-file))))))

(define (remember-file! path)
  "Remember PATH in the order the load first reached it."
  (unless (member path %files)
    (set! %files (append %files (list path)))))

(define (setting-key key)
  "Return KEY as a setting symbol, accepting `'name' or `#:name'."
  (cond
    [(symbol? key) key]
    [(keyword? key) (keyword->symbol key)]
    [else #f]))

(define (value-description spec)
  "The sentence a bad value's finding carries for SPEC."
  (case (key-spec-type spec)
    [(closed-set)
     (format #f "expected one of ~a"
             (string-join (map symbol->string (key-spec-choices spec)) ", "))]
    [(integer)
     (let ((minimum (key-spec-minimum spec))
           (maximum (key-spec-maximum spec)))
       (cond
         [(and minimum maximum)
          (format #f "expected an integer from ~a through ~a" minimum maximum)]
         [minimum (format #f "expected an integer at least ~a" minimum)]
         [maximum (format #f "expected an integer at most ~a" maximum)]
         [else "expected an integer"]))]
    [(duration) "expected a whole number of seconds or off"]
    [(boolean) "expected #t or #f"]
    [else "expected a value"]))

(define (normalise-value spec value)
  "Validate VALUE for SPEC, returning two values: accepted? and the value.

A closed-set value may be a symbol or a string, so `'dark' and `\"dark\"' name
the same choice; the accepted value is always the symbol in the table."
  (case (key-spec-type spec)
    [(closed-set)
     (let ((as-symbol (cond [(symbol? value) value]
                            [(string? value) (string->symbol value)]
                            [else #f])))
       (if (and as-symbol (memq as-symbol (key-spec-choices spec)))
         (values #t as-symbol)
         (values #f #f)))]
    [(integer)
     (if (integer? value)
       (values #t value)
       (values #f #f))]
    [(duration)
     (cond
       [(or (eq? value 'off) (equal? value "off")) (values #t 'off)]
       [(and (integer? value) (>= value 0)) (values #t value)]
       [else (values #f #f)])]
    [(boolean)
     (if (boolean? value)
       (values #t value)
       (values #f #f))]
    [else (values #f #f)]))

(define (check-bounds spec value)
  "Return a finding message when VALUE is outside SPEC's bounds, else #f."
  (if (eq? (key-spec-type spec) 'integer)
    (let ((minimum (key-spec-minimum spec))
          (maximum (key-spec-maximum spec)))
      (cond
        [(and minimum (< value minimum))
         (format #f "~a is below the minimum ~a" value minimum)]
        [(and maximum (> value maximum))
         (format #f "~a is above the maximum ~a" value maximum)]
        [else #f]))
    #f))

(define (set-setting! spec value)
  "Record VALUE for SPEC after validation, or a finding explaining the refusal."
  (receive (accepted? normalised) (normalise-value spec value)
           (if accepted?
             (let ((bounds (check-bounds spec normalised)))
               (if bounds
                 (add-finding! 'invalid-value
                               (format #f "invalid value ~s for ~a: ~a"
                                       value (key-spec-name spec) bounds))
                 (set! %explicit
                       (assq-set! %explicit (key-spec-name spec) normalised))))
             (add-finding! 'invalid-value
                           (format #f "invalid value ~s for ~a: ~a"
                                   value (key-spec-name spec)
                                   (value-description spec))))))

(define (record-pair! key value)
  "Validate and record one KEY/VALUE pair from a config file."
  (let ((name (setting-key key)))
    (cond
      [(not name)
       (add-finding! 'invalid-key
                     (format #f "a setting's name must be a symbol, not ~s" key))]
      [(eq? name 'allow-other-keys) #t]
      [else
        (let ((spec (key-spec-ref name)))
          (if spec
            (set-setting! spec value)
            (add-finding! 'unknown-key
                          (format #f "unknown setting ~a" name))))])))

(define (navigisto! . arguments)
  "Set one or more configuration rows, last write wins.

Each pair is a setting name and a value: @code{(navigisto! 'key-scheme 'vi
'tab-unload-idle 900)}.  A name may also be written as a keyword,
@code{#:key-scheme}.  @code{#:allow-other-keys} is accepted and ignored so a
file written for a newer build still reads in an older one; unknown names
remain findings rather than errors.  Repeated calls overlay the earlier ones."
  (let loop ((rest arguments))
    (cond
      [(null? rest) #t]
      [(let ((name (setting-key (car rest))))
         (eq? name 'allow-other-keys))
       (loop (if (and (pair? (cdr rest)) (boolean? (cadr rest)))
               (cddr rest)
               (cdr rest)))]
      [(null? (cdr rest))
       (add-finding! 'invalid-form
                     (format #f "setting ~s has no value" (car rest)))
       #t]
      [else
        (record-pair! (car rest) (cadr rest))
        (loop (cddr rest))])))

(define (resolve-include path)
  "Resolve PATH relative to the file that is including it."
  (if (absolute-file-name? path)
    path
    (in-vicinity (dirname (%current-file)) path)))

(define (config-user-module)
  "A fresh module with the two configuration forms and no browser bindings."
  (let ((module (make-module)))
    (module-use! module (resolve-module '(guile)))
    (module-define! module 'navigisto! navigisto!)
    (module-define! module 'navigisto-include navigisto-include)
    module))

(define (read-forms port module)
  "Evaluate every form from PORT in MODULE."
  (let loop ()
    (let ((form (read port)))
      (unless (eof-object? form)
        (eval form module)
        (loop)))))

(define (load-one-file path stack)
  "Evaluate PATH unless STACK already contains it."
  (let ((canonical (false-if-exception (canonicalize-path path))))
    (cond
      [(not canonical)
       (add-finding! 'unreadable
                     (format #f "cannot read configuration file ~a" path))]
      [(member canonical stack)
       (add-finding! 'include-cycle
                     (format #f "include cycle: ~a -> ~a"
                             (string-join (reverse stack) " -> ")
                             canonical))]
      [(>= (length stack) %maximum-include-depth)
       (add-finding! 'include-depth
                     (format #f "include depth of ~a exceeded at ~a"
                             %maximum-include-depth canonical))]
      [else
        (remember-file! canonical)
        (parameterize ((%current-file canonical)
                       (%include-stack (cons canonical stack)))
          (catch #t
                 (lambda ()
                   (let ((module (config-user-module)))
                     (call-with-input-file canonical
                                           (lambda (port) (read-forms port module)))))
                 (lambda (key . arguments)
                   (add-finding! 'unreadable
                                 (format #f "cannot evaluate ~a: ~a ~s"
                                         canonical key arguments)))))])))

(define (navigisto-include path)
  "Evaluate another configuration file, resolved beside the including file.

The included file gets the same two forms.  A missing file, an unreadable one
and a cycle are findings; the rest of the including file still loads."
  (unless (string? path)
    (add-finding! 'invalid-form
                  (format #f "navigisto-include expects a string, not ~s" path))
    (set! path #f))
  (when path
    (load-one-file (resolve-include path) (%include-stack)))
  #t)

(define (load-config-file path)
  "Read the configuration file PATH and return a @code{<config>}.

PATH may be @code{#f} for the defaults.  A missing or broken file is itself a
finding, so this always returns a configuration the session can start with."
  (reset-load!)
  (when path
    (load-one-file path '()))
  (make-config %explicit %findings %files))

(define (config-value config name)
  "Return NAME's effective value in CONFIG: its explicit value or its default."
  (let ((entry (assq name (config-explicit config))))
    (if entry
      (cdr entry)
      (let ((spec (key-spec-ref name)))
        (if spec
          (key-spec-default spec)
          #f)))))

(define (config-resolved config)
  "Return every inventory row as a @code{(name . value)} pair, in table order."
  (map (lambda (spec)
         (cons (key-spec-name spec) (config-value config (key-spec-name spec))))
       key-specs))

(define (config-ok? config)
  "Return @code{#t} when CONFIG produced no findings."
  (null? (config-findings config)))

(define (config-finding->string finding)
  "Render FINDING as one human-readable line, naming the file when known."
  (format #f "~a: ~a"
          (or (config-finding-file finding) "config")
          (config-finding-message finding)))

(define (config-diagnostics-text config)
  "Render every finding in CONFIG as lines, ending with a newline when any."
  (if (null? (config-findings config))
    ""
    (string-append
     (string-join (map config-finding->string (config-findings config)) "\n")
     "\n")))

(define (config-print-text config)
  "Render CONFIG's effective settings as `name = value' lines."
  (string-join
   (map (lambda (pair)
          (format #f "~a = ~s" (car pair) (cdr pair)))
        (config-resolved config))
   "\n"))

(define (default-value-text spec)
  "Render SPEC's default as Scheme source."
  (let ((value (key-spec-default spec)))
    (cond
      [(symbol? value) (format #f "'~a" value)]
      [else (format #f "~s" value)])))

(define (config-default-text)
  "Render the starter configuration file from the key-spec table."
  (string-append
   ";; navigisto's default configuration.\n"
   ";;\n"
   ";; Read with plain Scheme.  A name may be a symbol or a keyword; a\n"
   ";; closed-set value may be a symbol or a string.  Repeated calls overlay,\n"
   ";; and (navigisto-include \"fragment.scm\") reads another file beside this\n"
   ";; one.  Unknown settings are reported, never fatal.\n\n"
   (string-join
    (map (lambda (spec)
           (format #f ";; ~a\n(navigisto! '~a ~a)"
                   (key-spec-documentation spec)
                   (key-spec-name spec)
                   (default-value-text spec)))
         key-specs)
    "\n\n")
   "\n"))
