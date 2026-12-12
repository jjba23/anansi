;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Read and validate the user's config.scm (README.org, Section 4.4; task
;; M3-04).
;;
;; The file is Scheme, but it is not a program with access to the browser: the
;; module it runs in gets `anansi!' and `anansi-include' over the language,
;; and no browser or session bindings.  That keeps a configuration mistake a
;; diagnostic instead of a half-started session, and it keeps the file evaluable
;; by a checker that never connects a socket.
;;
;; Unknown settings are findings, not errors: a file written for a newer
;; anansi still starts an older one, and `--check-config' is where the user
;; learns which rows this build does not know.  A known setting with a bad value
;; is also a finding, and the default is what the session uses.
;;
;; A file that cannot be read whole is the one exception (M3-05).  An unclosed
;; form, or a form that raises, stops the load: the finding names the line and
;; quotes the form, and none of the file's settings are kept, because a
;; half-applied file is one the user cannot predict from the text they saved.  A
;; reload keeps the configuration already in force instead; a start-up load falls
;; back to the table's defaults.
;;
;; Every default comes from `(config key-specs)'.  This module adds semantics --
;; overlay, normalisation, includes, cycle detection, diagnostics -- but never a
;; second copy of a default.

(define-module (anansi config)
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
            config-fatal?
            config-finding-kind
            config-finding-message
            config-finding-file
            config-finding-line
            config-finding->string
            config-diagnostics-text
            config-print-text
            config-default-text
            config-file-stamp
            load-config-file
            anansi!
            anansi-include))

(define-record-type <finding>
  (make-finding kind message file line)
  config-finding?
  (kind config-finding-kind)
  (message config-finding-message)
  (file config-finding-file)
  ;; The line the form started on, when the finding is about a form.  It is kept
  ;; apart from the message so a caller can point at it without reading a
  ;; sentence, and the sentence names it too because that is what a person reads.
  (line config-finding-line))

(define-record-type <config>
  (make-config explicit findings files fatal)
  config?
  (explicit config-explicit)
  (findings config-findings)
  (files config-files)
  ;; Whether the file could not be read whole (M3-05).  A fatal config carries
  ;; no settings: a file that stopped half-way is not a configuration, and a
  ;; reload that applied the forms before the failure would leave a session
  ;; nobody can predict from the file they wrote.
  (fatal config-fatal?))

;; One load's state: the settings the file named, what was wrong with it, and
;; the files it reached.  A load owns its state through a parameter rather than a
;; module variable, because two loads can be in progress at once.  Veritas runs a
;; suite's tests in parallel fibers, and the scheduler preempts a fiber at safe
;; points, so one test can be suspended inside `load-config-file' while another
;; loads a different file.  A parameter is fiber-local, so each load reads and
;; writes only the state it made; with module variables, the interrupted load
;; wrote its findings into the other load's config and lost its own settings.
(define-record-type <load-state>
  (make-load-state explicit findings files fatal)
  load-state?
  (explicit load-state-explicit set-load-state-explicit!)
  (findings load-state-findings set-load-state-findings!)
  (files load-state-files set-load-state-files!)
  ;; Whether the file could not be read whole (M3-05).  A fatal load keeps no
  ;; settings, so a reload that saw one applies none of its forms.
  (fatal load-state-fatal? set-load-state-fatal!))

(define (mark-load-state-fatal! state)
  "Record that STATE's file could not be read whole."
  (set-load-state-fatal! state #t))

;; The state a call outside `load-config-file' writes into, such as `anansi!' at
;; a REPL.  No load returns it: it exists so such a call has a state to write
;; rather than failing on a parameter with no value.  Every load binds its own.
(define %load-state (make-parameter (make-load-state '() '() '() #f)))
(define %current-file (make-parameter #f))
;; The line the form being read or evaluated starts on.  It is a parameter for the
;; same reason the file is: an include nests inside the parent's load, and a
;; finding written in the included file must not name the parent's line.
(define %current-line (make-parameter #f))
(define %include-stack (make-parameter '()))
(define %maximum-include-depth 32)

(define (add-finding! kind message)
  "Record one diagnostic in the load in progress, against the file and line
being read."
  (let ((state (%load-state)))
    (set-load-state-findings!
     state
     (append (load-state-findings state)
             (list (make-finding kind message (%current-file) (%current-line)))))))

(define (remember-file! path)
  "Remember PATH in the order the load in progress first reached it."
  (let ((state (%load-state)))
    (unless (member path (load-state-files state))
      (set-load-state-files! state
                             (append (load-state-files state) (list path))))))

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
    [(string) "expected a string"]
    [(string-list) "expected a list of names, strings or symbols"]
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
    ;; A string row is text of any length, including the empty string, which a
    ;; mode reads as "nothing named": the user CSS row's empty default is the
    ;; honest way to say no file without a second `off' vocabulary.
    [(string)
     (if (string? value) (values #t value) (values #f #f))]
    ;; A list of names, where a name is a string or a symbol: a row such as
    ;; `modes' is written `("dark" "zoom")' by one person and `(dark zoom)' by
    ;; another, and both mean the same list.  The accepted value is always a list
    ;; of strings so that the reader of a row has one shape to handle.
    [(string-list)
     (if (and (list? value)
           (every (lambda (entry) (or (string? entry) (symbol? entry))) value))
       (values #t (map (lambda (entry)
                         (if (symbol? entry) (symbol->string entry) entry))
                       value))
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
                 (let ((state (%load-state)))
                   (set-load-state-explicit!
                    state
                    (assq-set! (load-state-explicit state)
                               (key-spec-name spec) normalised)))))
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

(define (anansi! . arguments)
  "Set one or more configuration rows, last write wins.

Each pair is a setting name and a value: @code{(anansi! 'key-scheme 'vi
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
    (module-define! module 'anansi! anansi!)
    (module-define! module 'anansi-include anansi-include)
    module))

;; The longest form a finding quotes, in characters.  A finding is one line and
;; one line is what an echo area row holds; a 400-character form would be a
;; paragraph nobody reads in a report.  The truncated form still says which one.
(define %maximum-form-length 120)

(define (one-line text)
  "Return TEXT with every newline folded to a space, so it fits one row."
  (string-map (lambda (char) (if (char=? char #\newline) #\space char)) text))

;; How many newlines FORM's source has, which is how many lines before the one
;; the reader stopped on the form began.  The full source is counted, not the
;; truncated quotation, so a long form still names the right line.
;;
;; Guile counts a port's lines from zero (`port-line' on the first line answers
;; 0), so every line a finding names is one more than the port's; a person's
;; editor counts from one, and that is who the sentence is for.
(define (form-newlines form)
  (let ((written (call-with-output-string (lambda (port) (write form port)))))
    (let loop ((index 0) (count 0))
      (if (>= index (string-length written))
        count
        (loop (+ index 1)
              (if (char=? (string-ref written index) #\newline)
                (+ count 1)
                count))))))

(define (form-text form)
  "Return FORM as the short one-line source a finding quotes."
  (let ((written (one-line (call-with-output-string
                             (lambda (port) (write form port))))))
    (if (> (string-length written) %maximum-form-length)
      (string-append (substring written 0 %maximum-form-length) "...")
      written)))

;; The sentence an exception raised by KEY with ARGUMENTS reads as.  Guile's own
;; reporter renders it -- "In procedure car: Wrong type (expecting pair): 1" --
;; so a finding is the interpreter's sentence rather than this module's guess at
;; it, folded onto one line because a finding is one row.
(define (raised-sentence key arguments)
  (one-line
   (string-trim-right
    (call-with-output-string
      (lambda (port) (print-exception port #f key arguments)))
    #\newline)))

;; Evaluate FORM in MODULE.  A form that raises ends the load: the failure is a
;; finding that names the line and the form, and what the file said before it is
;; not applied either, because a half-applied file is one the user cannot predict
;; from the text they saved.
(define (eval-form! form module)
  (let ((line (%current-line))
        (text (form-text form)))
    (catch #t
           (lambda () (eval form module) #t)
           (lambda (key . arguments)
             (mark-load-state-fatal! (%load-state))
             (add-finding! 'failed-form
                           (format #f "line ~a: ~a: ~a"
                                   (or line 0)
                                   text
                                   (raised-sentence key arguments)))
             #f))))

(define (read-forms port module)
  "Evaluate every form from PORT in MODULE, stopping at the first failure.

A reader failure is fatal like a raising form: a file with an unclosed
parenthesis has no form to evaluate there, and the load stops where the reader
did (M3-05)."
  (let loop ()
    (unless (load-state-fatal? (%load-state))
      (let* ((before (port-line port))
             (failed? #f)
             (form (catch #t
                          (lambda () (read port))
                          (lambda (key . arguments)
                            (set! failed? #t)
                            (mark-load-state-fatal! (%load-state))
                            (%current-line (+ 1 before))
                            (add-finding!
                             'failed-form
                             (format #f "line ~a: cannot read a form: ~a"
                                     (+ 1 before)
                                     (raised-sentence key arguments)))
                            #f))))
        (cond
          [failed? #f]
          [(eof-object? form) #t]
          [else
            ;; The reader leaves the port just after the form, so the line it
            ;; stopped on is the form's last one; the newlines inside the form say
            ;; how many lines up the form starts, which is the line an editor
            ;; shows.  The line is recorded here, in the extent that evaluates the
            ;; form: a parameter set inside a reading procedure would be unwound
            ;; before `eval-form!' could read it.
            (%current-line
             (max 1 (+ 1 (- (port-line port) (form-newlines form)))))
            (eval-form! form module)
            (loop)])))))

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
                       (%current-line #f)
                       (%include-stack (cons canonical stack)))
          (catch #t
                 (lambda ()
                   (let ((module (config-user-module)))
                     (call-with-input-file canonical
                                           (lambda (port)
                                             ;; A config file is Scheme source,
                                             ;; and a name or a title in it may
                                             ;; be outside ASCII; read it as the
                                             ;; UTF-8 every other store writes.
                                             (set-port-encoding! port "UTF-8")
                                             (read-forms port module)))))
                 ;; A failure outside a form is the file itself: open it failed, or
                 ;; the reader left something behind.  It is fatal for the same
                 ;; reason a failed form is, and it names the file rather than a
                 ;; line because there may be no line to name.
                 (lambda (key . arguments)
                   (mark-load-state-fatal! (%load-state))
                   (add-finding! 'unreadable
                                 (format #f "cannot read ~a: ~a"
                                         canonical
                                         (raised-sentence key arguments))))))])))

(define (anansi-include path)
  "Evaluate another configuration file, resolved beside the including file.

The included file gets the same two forms.  A missing file, an unreadable one
and a cycle are findings; the rest of the including file still loads."
  (unless (string? path)
    (add-finding! 'invalid-form
                  (format #f "anansi-include expects a string, not ~s" path))
    (set! path #f))
  (when path
    (load-one-file (resolve-include path) (%include-stack)))
  #t)

(define (load-config-file path)
  "Read the configuration file PATH and return a @code{<config>}.

PATH may be @code{#f} for the defaults.  A missing or broken file is itself a
finding, so this always returns a configuration the session can start with.

A file that could not be read whole -- an unclosed form, or a form that raised --
is *fatal*: it is reported with the line and the form, and none of its settings
are kept, so the answer is the table's defaults.  A caller that already has a
configuration (a reload, M3-05) keeps it instead of starting on a half-read file.

The load owns its settings, findings, file list and outcome for its dynamic
extent.  A second load started inside this one -- by a form, or by another fiber
while this one was suspended -- gets its own state and cannot change this
answer."
  (parameterize ((%load-state (make-load-state '() '() '() #f))
                 (%current-file #f)
                 (%current-line #f)
                 (%include-stack '()))
    (when path
      (load-one-file path '()))
    (let ((state (%load-state)))
      (make-config (if (load-state-fatal? state)
                     '()
                     (load-state-explicit state))
                   (load-state-findings state)
                   (load-state-files state)
                   (load-state-fatal? state)))))

(define (config-file-stamp path)
  "Return a value that changes when the file at PATH changes, or @code{#f}.

The stamp is the file's modification time and size: a save inside the same second
still changes the size, and a file replaced by a rename has a new time.  It is the
monitor's whole view of a file (M3-05) -- the session decides what a different
stamp means, and nothing here reads the configuration.  @code{#f} answers for a
path that names no file, which is also a value a monitor can compare."
  (false-if-exception
   (let ((info (stat path)))
     (cons (stat:mtime info) (stat:size info)))))

(define (config-value config name)
  "Return NAME's effective value in CONFIG: its explicit value or its default.

CONFIG may be @code{#f} -- a session that started without a file -- and then the
answer is the table's default, which is what that session is running.  The
alternative, refusing, would make every reader of a row handle two shapes for one
question, and the default is not a guess: it is the row's own."
  (let ((entry (and config (assq name (config-explicit config)))))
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
   ";; anansi's default configuration.\n"
   ";;\n"
   ";; Read with plain Scheme.  A name may be a symbol or a keyword; a\n"
   ";; closed-set value may be a symbol or a string.  Repeated calls overlay,\n"
   ";; and (anansi-include \"fragment.scm\") reads another file beside this\n"
   ";; one.  Unknown settings are reported, never fatal.\n\n"
   (string-join
    (map (lambda (spec)
           (format #f ";; ~a\n(anansi! '~a ~a)"
                   (key-spec-documentation spec)
                   (key-spec-name spec)
                   (default-value-text spec)))
         key-specs)
    "\n\n")
   "\n"))
