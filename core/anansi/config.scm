;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Read and validate the user's config.scm (README.md, the configuration; task
;; M3-04).
;;
;; The file is Scheme, but it is not a program with access to the browser: the
;; module it runs in gets `anansi!' and `anansi-include' over the language,
;; and no browser or session bindings.  That keeps a configuration mistake a
;; diagnostic instead of a half-started session, and it keeps the file evaluable
;; by a checker that never connects a socket.
;;
;; *The sandbox.*  "Over the language" is a contract, not a wish.  The config
;; file's module is built from `(guile)'s syntax and its pure procedures only:
;; every binding that would reach outside the file -- a process, the file system
;; but for `anansi-include', an input port, the network, the C library, the
;; module system, the process's own environment or lifetime -- is shadowed by a
;; procedure defined here that refuses to be called, in one sentence:
;;
;;   the config file may not run a process: `system' is not part of the
;;   configuration language
;;
;; `%refusals' below is that whole list, one row per family of reach, so adding
;; a name is one word.  A refusal is raised as `config-refused' and reaches the
;; caller on the path every other failure of a form takes: `eval-form!' turns it
;; into a `refused-form' finding that quotes the line and the form -- and none of
;; the file's settings are kept, because a file that asked to run a process is
;; not a configuration.  `--check-config' prints that finding and exits 1, like
;; any other.
;;
;; `@' and `@@' are syntax, so they are shadowed by syntax: `(@@ (anansi config)
;; load-config-file)' still names the loader's own definitions, which is how a
;; form starts a nested load, and every other module -- `(guile)' first, it is
;; where `system' lives -- is refused by name.  `getenv' stays: it reads a value
;; the environment already handed the process, changes nothing, and is how one
;; file serves two machines.
;;
;; *Includes.*  `anansi-include' is the only way a config reads another file.  A
;; path is relative, it resolves from the file that names it, and it may not
;; leave the *configuration root*, the directory of the top-level file: an
;; absolute path and a `..' that climbs above the root are refused, and so is a
;; file the lexical check accepted whose canonical path leaves the root through a
;; symlink.  The check is lexical, so it holds for a file that need not exist;
;; the refusal is a `refused-include' finding naming the path asked for and the
;; root it was refused against, and the rest of the including file still loads.
;; Cycle detection and the depth limit do not change.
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
  #:use-module (anansi list-source)
  #:use-module (ice-9 receive)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:export (config?
            config-explicit
            config-findings
            config-files
            config-value
            config-check-value
            config-overlay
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
            anansi-config
            anansi-include))

(define-record-type <finding>
  (make-finding kind message file line)
  config-finding?
  (kind %config-finding-kind)
  (message %config-finding-message)
  (file %config-finding-file)
  ;; The line the form started on, when the finding is about a form.  It is kept
  ;; apart from the message so a caller can point at it without reading a
  ;; sentence, and the sentence names it too because that is what a person reads.
  (line %config-finding-line))

(define (config-finding-kind finding)
  "Return the kind of @var{finding}: the category of config problem it reports."
  (%config-finding-kind finding))

(define (config-finding-message finding)
  "Return the sentence @var{finding} carries for a person to read."
  (%config-finding-message finding))

(define (config-finding-file finding)
  "Return the file @var{finding} is about, or @code{#f} when it is about no file."
  (%config-finding-file finding))

(define (config-finding-line finding)
  "Return the line @var{finding} points at, or @code{#f} when it points at none."
  (%config-finding-line finding))

(define-record-type <config>
  (make-config explicit findings files fatal)
  %config?
  (explicit %config-explicit)
  (findings %config-findings)
  (files %config-files)
  ;; Whether the file could not be read whole (M3-05).  A fatal config carries
  ;; no settings: a file that stopped half-way is not a configuration, and a
  ;; reload that applied the forms before the failure would leave a session
  ;; nobody can predict from the file they wrote.
  (fatal %config-fatal?))

(define (config? value)
  "Return @code{#t} when @var{value} is a loaded configuration."
  (%config? value))

(define (config-explicit config)
  "Return the settings @var{config}'s file named, as an alist of name to value."
  (%config-explicit config))

(define (config-findings config)
  "Return the findings @var{config} reported about the file it read."
  (%config-findings config))

(define (config-files config)
  "Return the files @var{config} read, the main file and its includes."
  (%config-files config))

(define (config-fatal? config)
  "Return @code{#t} when @var{config}'s file could not be read whole."
  (%config-fatal? config))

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
;; The directory of the top-level file of the load in progress: the boundary an
;; include may not leave.  It is a parameter for the reason the file is -- a load
;; started inside a load gets its own root.
(define %configuration-root (make-parameter #f))

;; ====== The sandbox: what the configuration language may not do ======

;; One row per family of reach: the phrase a refusal of that family's names
;; carries, then the names themselves.  Every name here is bound in a config
;; file's module to a procedure that refuses to be called, so the file reads a
;; sentence saying what it asked for and why it cannot have it, rather than an
;; unbound variable -- or a process.  This list is the contract; a name is one
;; word and nothing else in this module changes.
(define %refusals
  '(
    ;; A process: the config file is configuration, and starting a program is the
    ;; session's decision -- a mode declares the capability and the core asks.
    (process "run a process"
             system system* open-pipe open-pipe* open-input-pipe
             open-output-pipe primitive-fork execl execlp execle execv execve
             spawn)
    ;; The file system, but for `anansi-include', which checks where it goes: a
    ;; configuration that deletes or moves files is a program with a config
    ;; file's name.
    (files "create, move or change a file"
           delete-file rename-file truncate-file chmod chown mkdir rmdir
           copy-file symlink link)
    ;; Opening a file is reading one: `anansi-include' is the single door, so
    ;; that what a config reads is inside the root and in the load's bookkeeping.
    (file-reads "open a file that is not an include"
                open-file open-input-file open-output-file
                call-with-input-file call-with-output-file with-input-from-file
                with-output-to-file)
    ;; The datum readers, because the configuration is the file: values are
    ;; written in it, and waiting on a port that is not the file being read is a
    ;; hang the file did not ask for.
    (port-reads "read from an input port"
                read read-char peek-char read-line read-string read-delimited)
    ;; The module system, which is how a shadowed name is got back: `system' is
    ;; one `resolve-module' away from any module, and `eval' would run around
    ;; every refusal in this table.
    (module "reach the module system"
            eval primitive-eval eval-string load primitive-load
            primitive-load-path load-from-path load-compiled include
            include-from-path use-modules define-module resolve-module
            module-ref module-define! module-set! module-remove! module-variable
            variable-ref variable-set! module-use! module-use-interfaces!
            module-export! module-re-export! current-module set-current-module)
    ;; The network: a config file that opens a socket is a program dialling out,
    ;; and the checker that reads it never does.
    (network "use the network"
             socket connect bind listen accept shutdown)
    ;; The C library, which reaches the whole process behind Scheme's back.
    (foreign "call into the C library"
             dynamic-call dynamic-func dynamic-link dynamic-args-call
             dynamic-unlink)
    ;; The process itself: its working directory, its environment for the
    ;; children it starts, its mask, and its end.
    (state "change or end the process"
           chdir setenv unsetenv putenv exit quit primitive-exit
           emergency-exit umask)))

(define (written object)
  "OBJECT as the source text that reads back as it, for a sentence to quote."
  (format #f "~s" object))

(define (refusal-sentence family name)
  "The sentence refusing NAME, which reaches as FAMILY does."
  (string-append "the config file may not "
                 (cadr family)
                 ": `"
                 (symbol->string name)
                 "' is not part of the configuration language"))

(define (refusing-procedure family name)
  "Return the procedure NAME is bound to in a config file's module."
  (lambda arguments
    (throw 'config-refused (refusal-sentence family name))))

(define (install-refusals! module)
  "Bind every name %refusals lists in MODULE to a procedure that refuses it."
  (for-each
   (lambda (family)
     (for-each (lambda (name)
                 (module-define! module name (refusing-procedure family name)))
               (cddr family)))
   %refusals))

;; The modules a config file may reflect into, and why there is a list at all:
;; `(@@ (anansi config) load-config-file)' is how a form starts a nested load, and
;; the loader's own definitions are the configuration's machinery.  `(guile)' is
;; refused -- it is where `system' lives -- and so is every other module, which is
;; what makes shadowing `@@' worth anything.  Ownership matters as well as the
;; name: every module uses `(guile)', so a lookup that fell through to the used
;; modules would hand back `system' from the loader too.
(define %reflective-modules '((anansi config)))

(define (reflectable-module? module-name)
  "Whether MODULE-NAME is a module a config file may reflect into."
  (and (list? module-name)
    (every symbol? module-name)
    (member module-name %reflective-modules)))

(define (config-module-ref module-name name)
  "Return MODULE-NAME's own binding NAME, refusing every other reach.

A binding the loader compiled to a syntax -- `(srfi srfi-9)' turns a record
accessor into one -- is refused as well: a config reaches the loader's
procedures, and a form is not a procedure."
  (let* ((module (and (reflectable-module? module-name)
                   (false-if-exception (resolve-module module-name #f))))
         (variable (and module
                     (symbol? name)
                     (module-local-variable module name)))
         (value (and variable (variable-ref variable))))
    (cond
      [(not variable)
       (throw 'config-refused
              (string-append
               "the config file may not reach the module system: `"
               (written name)
               "' from `"
               (written module-name)
               "' is not an own definition of `(anansi config)'"))]
      [(macro? value)
       (throw 'config-refused
              (string-append
               "the config file may not reach the module system: `"
               (written name)
               "' from `"
               (written module-name)
               "' is a syntax, and a config reaches the loader's procedures"))]
      [else value])))

;; `@' and `@@' are syntax, so a procedure cannot stand in for them: it would
;; evaluate `(guile)' first and fail on an unbound variable instead of saying
;; what was refused.  The config file's module gets its own `@' and `@@' that
;; quote both halves of the form and answer through `config-module-ref', so the
;; refusal is a sentence naming the module and the name, and the nested load a
;; test or a debugging session starts still reads as the form it looks like.
(define (install-reflectors! module)
  "Bind `@' and `@@' in MODULE to the checking forms the language ships."
  (for-each
   (lambda (name)
     (eval (list 'define-syntax
                 name
                 '(syntax-rules ()
                    ((_ module-name setting)
                     (%anansi-module-ref 'module-name 'setting))))
           module))
   '(@ @@)))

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

;; A row whose text has a shape beyond "a string": a search URL template must be
;; an http or https address with `%s' where the encoded query goes, and each
;; `adblock-sources' entry must be "URL = PATH" with an HTTP or HTTPS URL.  The
;; empty search template is not checked -- it is how that row says "use the
;; preset" -- and a template with whitespace in it is refused because it is not
;; one URL.
(define (template-shape-finding name value)
  (case name
    [(search-engine-url)
     (cond
       [(string-null? value) #f]
       [(or (not (string-contains value "%s"))
         (not (or (string-prefix? "https://" value)
               (string-prefix? "http://" value)))
         (string-any char-whitespace? value))
        "expected an http or https URL template with %s where the query goes"]
       [else #f])]
    [(adblock-sources)
     (any list-source-finding value)]
    [else #f]))

(define (check-bounds spec value)
  "Return a finding message when VALUE is outside SPEC's bounds, else #f."
  (or (template-shape-finding (key-spec-name spec) value)
    (if (eq? (key-spec-type spec) 'integer)
      (let ((minimum (key-spec-minimum spec))
            (maximum (key-spec-maximum spec)))
        (cond
          [(and minimum (< value minimum))
           (format #f "~a is below the minimum ~a" value minimum)]
          [(and maximum (> value maximum))
           (format #f "~a is above the maximum ~a" value maximum)]
          [else #f]))
      #f)))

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

(define (config-check-value name value)
  "Return VALUE normalised for the setting NAME, or raise `config-error'.

This is the check `anansi!' makes of a row, exposed for a caller that has a value
in hand and no file: a UI preset's rows are validated where the preset is
applied, so a preset that names a setting with a value its row would refuse is a
refusal by name and not a setting nobody can predict."
  (let ((spec (key-spec-ref name)))
    (unless spec
      (scm-error 'config-error 'config-check-value
                 "~s is not a setting of the configuration inventory"
                 (list name) #f))
    (receive (accepted? normalised) (normalise-value spec value)
             (unless accepted?
               (scm-error 'config-error 'config-check-value
                          "~s is not a value ~a takes: ~a"
                          (list value name (value-description spec))
                          #f))
             (let ((bounds (check-bounds spec normalised)))
               (when bounds
                 (scm-error 'config-error 'config-check-value
                            "~s is not a value ~a takes: ~a"
                            (list value name bounds)
                            #f)))
             normalised)))

(define* (config-overlay config rows #:key (replace? #t))
  "Return a @code{<config>} like CONFIG with ROWS applied to its settings.

ROWS is an alist of setting name to value, and every row has to be a row of the
inventory with a value that row accepts -- a closed-set value may be a symbol or
its string, as in a file -- and anything else is refused by name, because an
overlay comes from a preset rather than from a file whose findings a person
reads.  With @var{replace?} @code{#t} (the default) a row wins over the setting
CONFIG's file named; with @code{#f} it fills in only a setting CONFIG did not
name, which is how a configuration names a preset as a starting point and still
wins with its own explicit row.

The findings, the files read and the fatal flag are CONFIG's: an overlay changes
settings, not the file that was read."
  (unless (config? config)
    (scm-error 'config-error 'config-overlay
               "an overlay is applied to a configuration, not ~s" (list config) #f))
  ;; The pairs are copied before `assq-set!' replaces one: the setter writes into
  ;; an existing pair, and CONFIG is a value two callers may both hold.  An
  ;; overlay that mutated its base would make a session's "previous settings" a
  ;; copy of the new ones, so a command that changed an appearance row would
  ;; compare the row against itself and send no new stylesheet.
  (let loop ((rest rows)
             (explicit (map (lambda (entry) (cons (car entry) (cdr entry)))
                            (config-explicit config))))
    (if (null? rest)
      (make-config explicit
                   (config-findings config)
                   (config-files config)
                   (config-fatal? config))
      (let* ((entry (car rest))
             (row (and (pair? entry) (car entry)))
             (value (and (pair? entry) (cdr entry))))
        (unless (and (pair? entry) (symbol? row))
          (scm-error 'config-error 'config-overlay
                     "a setting row is a (name . value) pair, not ~s" (list entry) #f))
        (let ((normalised (config-check-value row value)))
          (loop (cdr rest)
                (if (and (not replace?) (assq row explicit))
                  explicit
                  (assq-set! explicit row normalised))))))))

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

(define (alist-entry? entry)
  "Whether ENTRY is one setting clause, with a symbol or keyword name."
  (and (pair? entry)
    (or (symbol? (car entry)) (keyword? (car entry)))))

(define (alist-form? arguments)
  "Whether ARGUMENTS is the one-alist spelling of anansi!."
  (and (pair? arguments)
    (null? (cdr arguments))
    (let ((rows (car arguments)))
      (and (list? rows) (every alist-entry? rows)))))

(define (alist-entry-value entry)
  "Return the value ENTRY names, or a missing-value marker.

The entry may be dotted or a clause: @code{(key-scheme . cua)} and
@code{(key-scheme cua)} name the same value, and a list-valued setting may
write its entries either as @code{(modes dark zoom)} or as
@code{(modes (dark zoom))}.  A row with no value at all is refused where the
caller records it."
  (let* ((key (car entry))
         (name (setting-key key))
         (spec (and name (key-spec-ref name)))
         (tail (cdr entry)))
    (cond
      [(null? tail)
       (if (and spec (eq? (key-spec-type spec) 'string-list))
         '()
         '%missing)]
      [(not (pair? tail)) tail]
      [(and spec (eq? (key-spec-type spec) 'string-list))
       (if (and (null? (cdr tail)) (list? (car tail)))
         (car tail)
         tail)]
      [(null? (cdr tail)) (car tail)]
      [else tail])))

(define (record-alist-entry! entry)
  "Validate and record one clause ENTRY from anansi!'s alist spelling."
  (let ((value (alist-entry-value entry)))
    (if (eq? value '%missing)
      (add-finding! 'invalid-form
                    (format #f "setting ~s has no value" (car entry)))
      (record-pair! (car entry) value))))

(define (anansi! . arguments)
  "Set one or more configuration rows, last write wins.

Each pair is a setting name and a value: @code{(anansi! 'key-scheme 'vi
'tab-unload-idle 900)}.  A name may also be written as a keyword,
@code{#:key-scheme}.  A single alist may be passed instead:
@code{(anansi! '((key-scheme . vi) (tab-unload-idle . 900)))}.  An entry may be
a dotted pair or a clause, and a list-valued setting may write its items as
@code{(modes dark zoom)} or @code{(modes (dark zoom))}.

@code{#:allow-other-keys} is accepted and ignored so a file written for a
newer build still reads in an older one; unknown names remain findings rather
than errors.  Repeated calls overlay the earlier ones.  @code{anansi-config}
is the clause-grouped shorthand for the same rows."
  (cond
    [(alist-form? arguments)
     (for-each record-alist-entry! (car arguments))
     #t]
    [else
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
            (loop (cddr rest))]))]))

;; Set configuration rows, one clause at a time.  Each clause is
;; `(name value)`, such as `(key-scheme 'cua)`.  The clauses are applied in
;; order, the same way repeated `anansi!' calls are, so the last write wins.
;; For a list-valued row write the list as one value: `(modes '(dark zoom))`.
(define-syntax anansi-config
  (syntax-rules ::: ()
    ((_) (anansi!))
    ((_ (name value :::) rest :::)
     (begin
       (anansi! 'name value :::)
       (anansi-config rest :::)))))

;; ====== Where an include may go ======

(define (path-components path)
  "PATH split on `/', with the empty and `.' parts dropped."
  (remove (lambda (part) (or (string=? part "") (string=? part ".")))
          (string-split path #\/)))

(define (fold-parents components)
  "COMPONENTS with every `..' folded away, or #f when one has nothing to fold into.

The folding is lexical: no directory is read, so a path that does not exist
resolves the way it would once it does, and a `..' that climbs above the
configuration root cannot be mistaken for one that stays inside it."
  (let loop ((rest components) (kept '()))
    (cond
      [(null? rest) (reverse kept)]
      [(string=? (car rest) "..")
       (and (pair? kept) (loop (cdr rest) (cdr kept)))]
      [else (loop (cdr rest) (cons (car rest) kept))])))

(define (components-prefix? prefix components)
  "Whether COMPONENTS starts with PREFIX, component by component."
  (cond
    [(null? prefix) #t]
    [(null? components) #f]
    [(string=? (car prefix) (car components))
     (components-prefix? (cdr prefix) (cdr components))]
    [else #f]))

(define (components->path components)
  "The absolute path COMPONENTS name."
  (string-append "/" (string-join components "/")))

(define (configuration-root-of path)
  "The configuration root of the file PATH: the directory it really lives in.

The canonical directory, because a config file is often reached through a
symlink -- a dotfiles checkout is how many people keep one -- and the root it is
held to is the one the file really lives in, not the one the link looks like."
  (and path (false-if-exception (dirname (canonicalize-path path)))))

(define (configuration-root)
  "The configuration root of the load in progress, or #f outside a load."
  (%configuration-root))

(define (inside-root? path)
  "Whether PATH is the configuration root or lies under it."
  (let ((root (configuration-root)))
    (or (not root)
      (components-prefix? (path-components root) (path-components path)))))

(define (include-refusal path includer why)
  "The sentence refusing to include PATH, named by INCLUDER, for WHY."
  (format #f "refused include `~a' from ~a: ~a; the configuration root is ~a"
          path includer why (or (configuration-root) "unknown")))

(define (root-refusal path resolved)
  "The sentence refusing PATH, which the file system puts outside the root."
  (string-append "refused include `"
                 path
                 "': it resolves to "
                 resolved
                 ", outside the configuration root "
                 (or (configuration-root) "unknown")))

(define (resolve-include path)
  "Resolve PATH from the including file, answering the path or the refusal.

Two values: the path to load, or @code{#f} and the sentence that refuses it.  An
include is a relative path, it resolves from the file that names it, and it may
not leave the configuration root.  The check is lexical, so it holds for a file
that does not exist yet, and it is made before the file system is touched."
  (let* ((includer (%current-file))
         (resolved (and includer
                     (fold-parents
                      (append (path-components (dirname includer))
                              (path-components path)))))
         (wanted (and resolved (components->path resolved))))
    (cond
      [(not includer)
       (values #f
               (string-append "an include is named by a configuration file, "
                              "and no file is being loaded"))]
      [(absolute-file-name? path)
       (values #f (include-refusal path includer "an include is a relative path"))]
      [(not resolved)
       (values #f
               (include-refusal path includer "it climbs above the root"))]
      [(not (inside-root? wanted))
       (values #f
               (include-refusal path includer
                                (format #f
                                        "it resolves to ~a, outside the root"
                                        wanted)))]
      [else (values wanted #f)])))

;; The names a configuration file may use (M7-06's R-1).
;;
;; A positive allow-list rather than the whole interpreter behind a deny-list: a
;; settings file is `anansi!' rows and the Scheme a person needs to build their
;; arguments, and a name that is not here is an unbound variable the loader reports
;; as a finding instead of a capability nobody thought to refuse.  The list is
;; The testing and CI chapter's rule made mechanical -- "the config file is data, not code" --
;; and
;; what it deliberately leaves out is as much the point: no ports, no `eval', no
;; module system, no processes, no `dynamic-link'.  `%refusals' stays installed
;; beside it so that the dangerous names a person still reaches for get the
;; sentence that says *why* rather than "unbound variable".
;;
;; Every name is copied from the module that provides it (`(guile)' for the core
;; syntax and procedures, `(srfi srfi-1)' and `(srfi srfi-13)' for the list and
;; string libraries, `(ice-9 format)' for `format'), so the configuration language
;; offers exactly what this list says and nothing a future Guile release exports.
(define %language-names
     '(;; syntax -- `define-syntax' and `syntax-rules' are here because the loader
       ;; installs its own `@' and `@@' as syntax in this module (install-reflectors!),
       ;; and a config defining a macro of its own grants itself nothing.  The
       ;; auxiliary syntax (`...', `_', `else' and `=>') travels with it: a
       ;; `syntax-rules' form whose module cannot see `...' treats every ellipsis as
       ;; a pattern variable and refuses the macro, and the clause form this
       ;; language offers is a macro.
       define define-syntax syntax-rules ... _ else => lambda let let* letrec if cond
       case when unless and or begin do quote quasiquote unquote unquote-splicing set!
       values receive
     ;; equivalence, types, pairs
     not eq? eqv? equal? boolean? null? pair? list? string? number? vector? symbol?
     char? procedure?
     list cons car cdr caar cadr cdar cddr caddr cdddr cadddr
     append reverse length list-ref list-tail list->vector vector->list vector-ref
     vector-length make-vector vector-set! set-car! set-cdr! last last-pair
     ;; the list library
     map for-each filter remove delete delete-duplicates any every find fold fold-right
     iota append-map first second third memq memv member assq assv assoc assoc-ref apply
     ;; numbers
     + - * / = < > <= >= abs min max quotient remainder modulo floor ceiling round
     truncate expt number->string string->number integer? exact? inexact? zero?
     positive? negative? even? odd?
     ;; strings and characters
     string-append string-length string-ref substring string=? string<? string>?
     string-contains string-join string-split string-upcase string-downcase string-trim
     string-trim-both string-trim-right string-prefix? string-suffix?
     string-set! make-string string->symbol symbol->string string-map char=? char<?
     char->integer integer->char
     ;; the one reader of the outside world the language keeps, the sentence a form
     ;; can raise, and the formatter the manual's examples use
     getenv error format))

;; The modules a name in `%language-names' is looked up in, in order.
(define %language-modules
  '((guile) (srfi srfi-1) (srfi srfi-13) (ice-9 format) (ice-9 receive)))

;; Copy the allow-listed bindings into MODULE, syntax included.
;;
;; A binding is copied with its own value (`variable-ref'), which is how a syntax
;; transformer travels to another module as well as a procedure: the alternative,
;; `module-use!', would hand the module all of `(guile)' and the allow-list with it.
;; A name the list holds and no module provides is a bug in the list and is raised
;; where the configuration is loaded, not silently missing from a person's file.
(define (install-language! module)
  (for-each
   (lambda (name)
     (let loop ((modules %language-modules))
       (cond
         [(null? modules)
          (error 'install-language!
                 "the configuration language names ~a, and no module provides it"
                 name)]
         [else
           (let ((variable (module-variable (resolve-module (car modules)) name)))
             (if variable
               (module-define! module name (variable-ref variable))
               (loop (cdr modules))))])))
   %language-names)
  module)

(define (install-config-syntax! module)
  "Bind the `anansi-config' clause form in MODULE.

A syntax binding cannot travel through `module-define!' from the loader's own
module, so the form is installed the same way `@' and `@@' are: by evaluating
the definition in the module the configuration file reads."
  ;; The custom ellipsis is what lets the rule be installed in a module whose
  ;; language is the allow-list: the copied `syntax-rules` compares a bare
  ;; `...` with `(guile)`'s binding, and an allow-list module has a copy rather
  ;; than an import, so a bare ellipsis would be read as a pattern variable.
  (eval '(define-syntax anansi-config
           (syntax-rules ::: ()
             ((_) (anansi!))
             ((_ (name value :::) rest :::)
              (begin
                (anansi! 'name value :::)
                (anansi-config rest :::)))))
        module)
  module)

(define (config-user-module)
  "A fresh module with the three configuration forms, the language and refusals.

The language is the allow-list `%language-names' imports, not the whole of
`(guile)' (M7-06's R-1): the syntax and the pure procedures a settings file needs,
and nothing else.  Every name `%refusals' lists is then shadowed by a refusing
procedure, so a name a person reaches for anyway gets the sentence that says why,
and `@' and `@@' by checking syntax.  A module per file keeps one include's
definitions and its rebindings out of the next file's."
  (let ((module (make-module)))
    (install-language! module)
    (module-define! module 'anansi! anansi!)
    (module-define! module 'anansi-include anansi-include)
    (module-define! module '%anansi-module-ref config-module-ref)
    (install-config-syntax! module)
    (install-refusals! module)
    (install-reflectors! module)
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

;; Evaluate FORM in MODULE.  A form that raises -- or that asks for a name the
;; configuration language refuses -- ends the load: the failure is a finding that
;; names the line and the form, and what the file said before it is not applied
;; either, because a half-applied file is one the user cannot predict from the
;; text they saved.
;;
;; A refusal is its own kind of finding because it is a different thing to
;; report: `refused-form' says the file tried to leave the language, and its
;; sentence is the sandbox's, not the interpreter's.  Both are fatal, so
;; `--check-config' exits 1 on either.
(define (eval-form! form module)
  (let ((line (%current-line))
        (text (form-text form)))
    (catch #t
           (lambda () (eval form module) #t)
           (lambda (key . arguments)
             (let ((refused? (eq? key 'config-refused)))
               (mark-load-state-fatal! (%load-state))
               (add-finding! (if refused? 'refused-form 'failed-form)
                             (format #f "line ~a: ~a: ~a"
                                     (or line 0)
                                     text
                                     (if refused?
                                       (car arguments)
                                       (raised-sentence key arguments))))
               #f)))))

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
  "Evaluate PATH unless STACK already contains it or it leaves the root.

The root check is made twice on purpose: `resolve-include' refuses an include
lexically, and this one compares the path the file system answers with once the
file exists, so a link inside the root that points outside it is refused too."
  (let ((canonical (false-if-exception (canonicalize-path path))))
    (cond
      [(not canonical)
       (add-finding! 'unreadable
                     (format #f "cannot read configuration file ~a" path))]
      [(not (inside-root? canonical))
       (add-finding! 'refused-include (root-refusal path canonical))]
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

The included file gets the same two forms, the same language and the same
refusals, and it may not leave the configuration root -- the directory of the
top-level file.  A missing file, an unreadable one, a cycle and a path that is
absolute or climbs out of the root are findings; the rest of the including file
still loads."
  (cond
    [(not (string? path))
     (add-finding! 'invalid-form
                   (format #f "anansi-include expects a string, not ~s" path))]
    [else
      (receive (resolved refusal) (resolve-include path)
               (if refusal
                 (add-finding! 'refused-include refusal)
                 (load-one-file resolved (%include-stack))))])
  #t)

;; How long a configuration file may take to evaluate before the load is refused,
;; in seconds (M7-06's R-1).  A person's settings are a page of `anansi!' rows, so
;; a load that runs longer than this is a loop and not a setting; the bound is a
;; wall clock because the language has no step counter and Guile's interpreter has
;; no hook to give one.
(define %evaluation-seconds 5)

(define* (load-config-file path #:key (evaluation-seconds %evaluation-seconds))
  "Read the configuration file PATH and return a @code{<config>}.

PATH may be @code{#f} for the defaults.  A missing or broken file is itself a
finding, so this always returns a configuration the session can start with.

A file that could not be read whole -- an unclosed form, a form that raised, or a
form that asked for something the configuration language refuses -- is *fatal*:
it is reported with the line and the form, and none of its settings are kept, so
the answer is the table's defaults.  A caller that already has a configuration (a
reload, M3-05) keeps it instead of starting on a half-read file.

The load owns its settings, findings, file list, root and outcome for its dynamic
extent.  A second load started inside this one -- by a form, or by another fiber
while this one was suspended -- gets its own state and cannot change this
answer.

The evaluation is bounded in wall-clock time (M7-06's R-1, ADR-079): a load that
runs longer than @var{evaluation-seconds} is refused with a @code{timeout}
finding that is fatal like a refused form, so a loop in a config cannot hang
@code{--check-config} or a reload.  The bound is a real alarm -- SIGALRM, through
a continuation -- because the language has no step counter and the interpreter
offers no hook to count one."
  (parameterize ((%load-state (make-load-state '() '() '() #f))
                 (%current-file #f)
                 (%current-line #f)
                 (%include-stack '())
                 (%configuration-root (configuration-root-of path)))
    (when path
      (let ((previous #f)
            (seconds (max 1 (inexact->exact (ceiling evaluation-seconds)))))
        (let ((timed-out
               (call-with-current-continuation
                 (lambda (return)
                   (set! previous
                         (sigaction SIGALRM (lambda (signal) (return #t))))
                   (alarm seconds)
                   (load-one-file path '())
                   (alarm 0)
                   #f))))
          (alarm 0)
          ;; Put the handler back exactly as it was: the escape above belongs to
          ;; this call's continuation, so a SIGALRM after it returned must not be
          ;; answered with a jump into a continuation that is gone.
          (when (pair? previous)
            (sigaction SIGALRM (car previous) (cdr previous)))
          (when timed-out
            (mark-load-state-fatal! (%load-state))
            (add-finding!
             'timeout
             (format #f
                     (string-append
                      "the configuration did not finish loading in ~a second~a, "
                      "so it is refused: a loop is not a setting")
                     seconds
                     (if (= seconds 1) "" "s")))))))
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
  "Render SPEC's default as Scheme source that reads back as it.

A symbol and a list are written quoted: `(anansi! 'modes ())` would be the
starter file asking Scheme to apply nothing, and a starter file the reader
refuses is the worst one to hand a person."
  (let ((value (key-spec-default spec)))
    (cond
      [(symbol? value) (format #f "'~a" value)]
      [(list? value) (format #f "'~s" value)]
      [else (format #f "~s" value)])))

(define (config-default-text)
  "Render the starter configuration file from the key-spec table."
  (string-append
   ";; anansi's default configuration.\n"
   ";;\n"
   ";; Read with plain Scheme.  `anansi-config` groups the rows by name; a\n"
   ";; closed-set value may be a symbol or a string.  `anansi!` sets the same\n"
   ";; rows a pair at a time or from an alist, and repeated rows overlay, last\n"
   ";; write wins.  `(anansi-include \"local/keys.scm\")` reads another file\n"
   ";; beside this one.  Unknown settings are reported, never fatal.\n\n"
   "(anansi-config\n"
   (string-join
    (map (lambda (spec)
           (format #f "  ;; ~a\n  (~a ~a)"
                   (key-spec-documentation spec)
                   (key-spec-name spec)
                   (default-value-text spec)))
         key-specs)
    "\n\n")
   ")\n"))
