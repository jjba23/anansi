;; anansi -- the password manager's engine-neutral model
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The core half of M5-03: credentials keyed by origin, a backend that lists and
;; saves them, and the two content scripts a page is filled and read with.
;;
;; *The backend is a value, not a global.*  A password manager is a store a
;; person already has -- `pass` is the shipped adapter -- and the core must be
;; able to exist without one.  `make-password-backend' therefore takes two
;; procedures, `list' and `save', and a session with no backend refuses the
;; password commands by name.  Tests hand over a closure; the program hands over
;; `make-pass-backend' with a runner.  The model never resolves the password-store
;; path and never keeps a secret in a module variable; the program's runner is the
;; one place that names `pass` as a process.
;;
;; *The origin is the key.*  A login belongs to the site it was saved for, and
;; `(anansi privacy)' already canonicalises an origin for permissions.  The same
;; rule applies here: `https://Example.COM/login?next=1' and
;; `https://example.com/' are one origin, and a path or a query never makes a
;; second credential.
;;
;; *Fill and save are page scripts.*  The core does not parse HTML.  It builds
;; one JavaScript expression that finds the username and password inputs, sets
;; their values through the native setter so a framework sees the change, and
;; dispatches `input' and `change'; the host evaluates it through the existing
;; `view.command' `evaluate' command.  Saving reads the two values back as JSON
;; and gives them to the backend.  The strings travel into the page as JSON
;; literals, so a username containing a quote cannot change the script.
;;
;; *A locked store is a refusal, not a crash.*  Every backend failure is a
;; `password-error' with a sentence that says what the store did; the session
;; turns it into a `command-error' the person can read.  A missing `pass'
;; executable is the same kind of answer.
;;
;; Nothing here runs on a frame or a request path, and nothing here names an OS,
;; a path or an environment variable (invariant 12).

(define-module (anansi password)
  #:declarative? #t
  #:use-module (anansi privacy)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (json)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:use-module (web uri)
  #:export (credential?
            credential-origin
            credential-username
            credential-secret
            credential-name
            make-credential
            credential-default-name
            credential-same-origin?
            password-backend?
            password-backend-name
            password-backend-list
            password-backend-save
            make-password-backend
            make-pass-backend
            make-keepassxc-backend
            make-onepassword-backend
            pass-entry-path
            keepassxc-entry-path
            pass-list-output->names
            parse-pass-output
            credential-fill-script
            credential-extract-script
            parse-form-extraction))

;; Raise the password manager's own refusal.  The key is separate from the
;; privacy store's and the session's, so a caller can tell a locked store from a
;; missing form.
(define (refuse procedure message . arguments)
  (apply scm-error 'password-error procedure message arguments (list #f)))

;; ====== One credential ======

;; One login: the site it belongs to, the name the person types, the secret, and
;; the backend's own name for the entry (a `pass` path, for example).  The secret
;; is a string because the page's input value is a string; it is never written to
;; *Messages*, an echo row or a release note.
(define-record-type <credential>
  (%make-credential origin username secret name)
  %credential?
  (origin %credential-origin)
  (username %credential-username)
  (secret %credential-secret)
  (name %credential-name))

(define (credential? value)
  "Return @code{#t} when @var{value} is a saved credential."
  (%credential? value))

(define (credential-origin credential)
  "Return the canonical origin @var{credential} signs in to."
  (%credential-origin credential))

(define (credential-username credential)
  "Return the username @var{credential} signs in with."
  (%credential-username credential))

(define (credential-secret credential)
  "Return the secret @var{credential} holds; never print it."
  (%credential-secret credential))

(define (credential-name credential)
  "Return the backend's own name for @var{credential}'s entry, such as a `pass` path."
  (%credential-name credential))

;; A secret and a user name are one line each: `pass` stores the first line as
;; the password, and a newline would turn one credential into a malformed entry.
(define (check-line procedure field value)
  (unless (and (string? value) (not (string-null? value))
            (not (string-contains value "\n"))
            (not (string-contains value "\r")))
    ;; A rejected secret is not repeated: the sentence goes to *Messages*, and a
    ;; newline in a secret is exactly the case where showing it would be worst.
    (if (string=? field "secret")
      (refuse procedure "a credential's secret is one non-empty line")
      (refuse procedure "a credential's ~a is one non-empty line, not ~s"
              field value)))
  value)

;; The `pass` backend is a convention over the standard password-store tree:
;; `web/SCHEME/HOST[:PORT]/USERNAME`; the scheme and port keep origins apart.
;; It is a convention because `pass` has no index and no metadata schema; a
;; person can read the tree without this browser, and a credential saved here is
;; visible to `pass show web/https/news.example.com/alice`.
;; A host and a user name are reduced to one path segment: a slash, a backslash,
;; a control character and the two parent names are refused rather than silently
;; changing the path.  The default name uses the same path, so a prompt cannot
;; show a path the backend does not use.
(define (entry-segment procedure backend field value)
  (unless (and (string? value) (not (string-null? value)))
    (refuse procedure "a ~a ~a is a non-empty string, not ~s" backend field value))
  (unless (and (not (string=? value ".")) (not (string=? value "..")))
    (refuse procedure "a ~a ~a cannot be . or .., and ~s is" backend field value value))
  (let ((clean (string-map (lambda (character)
                             (if (or (char=? character #\/)
                                   (char=? character #\\)
                                   (char=? character #\nul)
                                   (< (char->integer character) 32))
                               #\-
                               character))
                           value)))
    (if (string-null? clean)
      (refuse procedure "a ~a ~a has no name left after cleaning ~s" backend field value)
      clean)))

(define (pass-segment procedure field value)
  (entry-segment procedure "pass" field value))

;; The directory for one origin, and the only place that spells the layout.  The
;; scheme and a non-default port are part of the origin, so they are part of the
;; path: an http login and an https login on the same host must not overwrite one
;; another, and neither must two ports.
(define (credential-root procedure backend origin)
  (let* ((canonical (or (url-origin origin)
                      (refuse procedure "~s is not an http or https origin" origin)))
         (uri (string->uri canonical))
         (scheme (let ((value (uri-scheme uri)))
                   (if (symbol? value) (symbol->string value) value)))
         (host (entry-segment procedure backend "host" (uri-host uri)))
         (port (uri-port uri))
         (authority (if port
                      (string-append host ":" (number->string port))
                      host)))
    (string-append "web/" scheme "/" authority)))

(define (pass-root origin)
  (credential-root 'pass-root "pass" origin))

(define (pass-entry-path origin username)
  "Return the `pass` path for USERNAME at ORIGIN.

The layout is @code{web/SCHEME/HOST[:PORT]/USERNAME}; the scheme and port keep
two origins that share a host from sharing one password.
"
  (string-append (pass-root origin) "/"
                 (pass-segment 'pass-entry-path "username" username)))

(define (credential-default-name origin username)
  "Return the display name of a credential for ORIGIN and USERNAME.

The name is @code{web/SCHEME/HOST[:PORT]/USERNAME}, the path the shipped `pass`
backend uses, because a person reading a prompt should see where the backend
keeps the entry.
A backend with another shape replaces it through @code{make-credential}'s
@code{#:name}.
"
  (pass-entry-path origin username))

(define* (make-credential #:key origin username secret (name #f))
  "Return a credential for ORIGIN, USERNAME and SECRET.

ORIGIN is canonicalised with `(anansi privacy)'s `url-origin', so a path never
makes a second login.  USERNAME and SECRET are one non-empty line each; NAME is
the backend's display name and defaults to @code{web/SCHEME/HOST[:PORT]/USERNAME}.  The secret
is returned by `credential-secret' for the fill script and by nothing else.
"
  (let* ((origin (or (url-origin origin)
                   (refuse 'make-credential
                           "~s is not an http or https origin a credential can name"
                           origin)))
         (username (check-line 'make-credential "username" username))
         (secret (check-line 'make-credential "secret" secret))
         (name (or name (credential-default-name origin username))))
    (unless (string? name)
      (refuse 'make-credential "a credential's name is a string, not ~s" name))
    (%make-credential origin username secret name)))

(define (credential-same-origin? credential origin)
  "Return @code{#t} when CREDENTIAL belongs to ORIGIN, after canonicalising both."
  (unless (credential? credential)
    (refuse 'credential-same-origin? "a credential is expected here, not ~s" credential))
  (let ((other (url-origin origin)))
    (and other (string=? (credential-origin credential) other))))

;; ====== The backend ======

;; A backend names itself and answers two questions: list the credentials for an
;; origin, and save one.  Both procedures may raise `password-error'; a read-only
;; backend leaves `save' at `#f', and the save command says so by name.
(define-record-type <password-backend>
  (%make-password-backend name list-procedure save-procedure)
  %password-backend?
  (name %password-backend-name)
  (list-procedure %password-backend-list)
  (save-procedure %password-backend-save))

(define (password-backend? value)
  "Return @code{#t} when @var{value} is a password backend."
  (%password-backend? value))

(define (password-backend-name backend)
  "Return @var{backend}'s name, the word a report and the configuration use."
  (%password-backend-name backend))

(define (password-backend-list backend)
  "Return @var{backend}'s list procedure, which answers its saved credentials."
  (%password-backend-list backend))

(define (password-backend-save backend)
  "Return @var{backend}'s save procedure, which stores one credential."
  (%password-backend-save backend))

(define* (make-password-backend #:key (name "backend") (list #f) (save #f))
  "Return a password backend named NAME with LIST and SAVE procedures.

LIST is called with a canonical origin and answers a list of credentials.  SAVE
is called with one credential and answers the stored credential (or the same one
when the backend has no richer value).  Either may raise `password-error' with a
sentence that says why, which is how a locked store is reported.  A `#f' SAVE
makes the backend read-only; the save command refuses it by name rather than
pretending the secret was stored.
"
  (unless (and (string? name) (not (string-null? name)))
    (refuse 'make-password-backend "a backend's name is a non-empty string, not ~s" name))
  (when list
    (unless (procedure? list)
      (refuse 'make-password-backend "a backend's list is a procedure or #f, not ~s" list)))
  (when save
    (unless (procedure? save)
      (refuse 'make-password-backend "a backend's save is a procedure or #f, not ~s" save)))
  (%make-password-backend name list save))

;; The lines `pass ls web/SCHEME/HOST[:PORT]` prints are a tree: a root path, then names under
;; it with box-drawing prefixes.  This reader keeps the names and drops the
;; prefixes; it does not try to reconstruct the tree, because only one level is
;; wanted.  The root, a nested entry and a name with a path or a trailing slash
;; are not entries.  `tree` prints a subdirectory as a plain name with no slash,
;; so this reader cannot tell one from a login: the backend asks `pass show`
;; whether the name is a leaf.
;;
;; The drawing is recognised as whole tokens, not as a set of characters, because
;; `-` and `+` can start a user name: in `|-- -alice' the first hyphen run is the
;; tree and the second belongs to the name.  A character set would answer
;; `alice' for that line and store the login under a user name the person never
;; typed.
;; `pass ls' runs `tree -C', and tree colorizes even when its output is a pipe;
;; pass's own sed expression strips the `.gpg' between SGR codes, which is how a
;; real answer arrives.  The color is drawing like the branches, so it is removed
;; before a name is read.  Only the SGR form -- ESC [ digits and semicolons m --
;; is stripped; an escape that is not that is left as text, because a store may
;; name an entry with anything.
(define (strip-sgr-escapes line)
  "Return LINE without the ANSI SGR color sequences `tree' puts around a name."
  (let loop ((index 0) (result '()))
    (cond
      [(>= index (string-length line))
       (list->string (reverse result))]
      [(and (char=? (string-ref line index) #\x1b)
         (< (+ index 1) (string-length line))
         (char=? (string-ref line (+ index 1)) #\[))
       (let skip ((end (+ index 2)))
         (cond
           [(>= end (string-length line))
            ;; An unterminated sequence draws nothing, and the rest of the line
            ;; is not a name either.
            (list->string (reverse result))]
           [(char=? (string-ref line end) #\m)
            (loop (+ end 1) result)]
           [(or (char-numeric? (string-ref line end))
              (char=? (string-ref line end) #\;))
            (skip (+ end 1))]
           ;; Not an SGR sequence after all: the ESC is text.
           [else (loop (+ index 1) (cons #\x1b result))]))]
      [else (loop (+ index 1) (cons (string-ref line index) result))])))

(define %pass-tree-prefixes
  (list "├── " "└── " "|-- " "`-- " "+-- "))

;; The indent a nested entry carries before its own prefix.  A credential belongs
;; to one origin's own level, so a nested entry is dropped rather than stored with
;; the drawing still in its name.
(define %pass-tree-indents
  (list "│   " "|   " "    "))

;; One `pass ls` line without its drawing, or #f when it names no entry: the
;; root, a nested entry, a name with a path or a trailing slash and an empty line
;; are not leaves one level down.  A name may contain a space; only the leading
;; tokens are decoration.
(define (pass-tree-name line)
  (let* ((rest (strip-sgr-escapes line))
         (prefix (find (lambda (candidate) (string-prefix? candidate rest))
                       %pass-tree-prefixes))
         (name (string-trim-both
                (if prefix
                  (substring rest (string-length prefix) (string-length rest))
                  rest))))
    (and (not (find (lambda (candidate) (string-prefix? candidate rest))
                    %pass-tree-indents))
      (not (string-null? name))
      (not (string-suffix? "/" name))
      (not (string-contains name "/"))
      name)))

(define (pass-list-output->names output)
  "Return the entry names in `pass ls`'s OUTPUT, in the order it printed them.

The names are one level under the root the caller asked for.  The tree's
box-drawing characters, its ASCII stand-ins and the spaces that indent them are
decoration, not part of a name, and the root, a nested entry and a name with a
path or a trailing slash are not returned.  A subdirectory that `tree` prints as
a plain name is returned, because that drawing has no mark for one; the backend
asks `pass show` whether the name is a leaf.  Decoration is matched as whole
tokens, so a name that starts with `-' or `+' -- `-alice', `++both' -- keeps
every character.
"
  (filter-map pass-tree-name (string-split output #\newline)))

;; One `pass show` answer: the first line is the secret, and a later
;; `username: ...` line may override the path's last component.  The parser is
;; deliberately small: `pass` entries are free text, and a browser must not
;; pretend it understands a format the store does not define.
(define (parse-pass-output output path)
  "Return `(secret . username)` from one `pass show` OUTPUT and its PATH.

The first line is the secret.  A later line of the form
@code{username: VALUE} is the user name; without one the path's last component is
the user name.  An empty output is a refusal naming PATH.
"
  (let* ((lines (map (lambda (line)
                       (if (string-suffix? "\r" line)
                         (string-drop-right line 1)
                         line))
                     (string-split output #\newline)))
         (secret (and (pair? lines) (car lines)))
         (metadata (if (pair? lines)
                     (filter (lambda (line) (not (string-null? line))) (cdr lines))
                     '()))
         (username-line (find (lambda (line)
                                (string-prefix? "username:" line))
                              metadata))
         (username (if username-line
                     (string-trim-both (substring username-line 9))
                     (basename path))))
    (unless (and secret (not (string-null? secret)))
      (refuse 'parse-pass-output "the pass entry ~a is empty" path))
    (unless (and username (not (string-null? username)))
      (refuse 'parse-pass-output "the pass entry ~a has no user name" path))
    (cons secret username)))

;; Run one pass command and answer `(status . output)`.  The runner is injected:
;; the module does not know how a process is started, and a test supplies a
;; scripted one.  A runner that cannot start pass at all may answer status 127.
(define (pass-run runner mode arguments stdin)
  (let ((result (runner mode arguments stdin)))
    (unless (and (pair? result) (integer? (car result)) (string? (cdr result)))
      (refuse 'pass-run "a pass runner answers (status . output), not ~s" result))
    result))

(define (pass-refusal procedure path status)
  (refuse procedure
          (string-append "the pass store could not read ~a (status ~a); "
                         "it may be locked or the entry may be gone")
          path status))

(define (pass-list runner origin)
  (let* ((canonical (or (url-origin origin)
                      (refuse 'pass-list "~s is not an http or https origin" origin)))
         (root (pass-root canonical))
         (answer (pass-run runner 'read (list "ls" root) #f))
         (status (car answer))
         (output (cdr answer)))
    (cond
      [(zero? status)
       (sort (filter-map (lambda (username)
                           (let* ((path (string-append root "/" username))
                                  (shown (pass-run runner 'read (list "show" path) #f)))
                             ;; `tree` prints a subdirectory as a name with no
                             ;; slash, so `pass show` is the test that a name is
                             ;; a leaf.  Status 1 with no output means no entry
                             ;; there, not a locked store: a lock writes to
                             ;; stderr, which the runner does not capture.
                             (if (and (= 1 (car shown)) (string-null? (cdr shown)))
                               #f
                               (begin
                                 (unless (zero? (car shown))
                                   (pass-refusal 'pass-list path (car shown)))
                                 (let ((parsed (parse-pass-output (cdr shown) path)))
                                   (%make-credential canonical (cdr parsed)
                                                     (car parsed) path))))))
                         (pass-list-output->names output))
             (lambda (left right)
               (string<? (credential-username left) (credential-username right))))]
      ;; `pass` answers a missing subtree on stderr, which the runner does not
      ;; capture: status 1 with no output is therefore "no entries here", not a
      ;; locked store.  Any other non-zero status keeps its sentence.
      [(and (= status 1) (string-null? (string-trim-both output))) '()]
      [(string-contains output "not in the password store") '()]
      [else (pass-refusal 'pass-list root status)])))

(define (pass-save runner credential)
  (let* ((path (pass-entry-path (credential-origin credential)
                                (credential-username credential)))
         (contents (string-append (credential-secret credential) "\n"
                                  "username: " (credential-username credential) "\n"
                                  "url: " (credential-origin credential) "\n"))
         (answer (pass-run runner 'write
                           (list "insert" "-m" "-f" path)
                           contents))
         (status (car answer)))
    (unless (zero? status)
      (refuse 'pass-save
              "the pass store refused ~a (status ~a); it may be locked"
              path status))
    (%make-credential (credential-origin credential)
                      (credential-username credential)
                      (credential-secret credential)
                      path)))

(define (make-pass-backend runner)
  "Return a password backend over `pass`, using RUNNER for every command.

RUNNER is called as @code{(runner MODE ARGUMENTS STDIN)} and answers
@code{(STATUS . OUTPUT)}.  ARGUMENTS are the subcommand and its own arguments;
the runner supplies the executable, once.  MODE is `read' for `pass ls` and
`pass show', and `write' for `pass insert'; STDIN is the text to write or `#f'.
The adapter never resolves a password-store path and never puts a secret in an
argument: a saved secret goes to `pass insert` on standard input, and only the
entry path is an argument.  A standard store is used, so the entries are `pass`
entries a person can read outside anansi.
"
  (unless (procedure? runner)
    (refuse 'make-pass-backend "a pass runner is a procedure, not ~s" runner))
  (%make-password-backend
   "pass"
   (lambda (origin) (pass-list runner origin))
   (lambda (credential) (pass-save runner credential))))

;; ====== The KeePassXC backend ======

;; KeePassXC is a database, not a tree, and `keepassxc-cli` is stateless: each
;; command opens the database, reads its password, does one thing and exits.
;; The adapter keeps the same origin-keyed convention as `pass` -- the group
;; `web/SCHEME/HOST[:PORT]` and one entry per user name -- so a person can move
;; between the stores without learning a second layout.  The entry title is the
;; cleaned user name; the UserName attribute keeps the exact name.
;;
;; The database password is never an argument.  The caller supplies a thunk that
;; answers it, and the adapter writes it to standard input before the command's
;; own input.  `keepassxc-cli` has no `--pw-stdin` option: it reads the password
;; from the terminal or from a pipe, so a pipe is the only non-interactive way.
;; A key file is a path argument; a database with no password uses
;; `--no-password`.

(define (keepassxc-segment procedure field value)
  (entry-segment procedure "KeePassXC" field value))

(define (keepassxc-entry-path origin username)
  "Return the KeePassXC entry path for USERNAME at ORIGIN.

The group is @code{web/SCHEME/HOST[:PORT]}, the same origin-keyed layout the
`pass` adapter uses, and the entry title is USERNAME with a slash, a backslash
and a control character replaced by @code{-}.  The UserName attribute keeps the
exact name, so cleaning the title never changes the login.
"
  (string-append (credential-root 'keepassxc-entry-path "KeePassXC" origin) "/"
                 (keepassxc-segment 'keepassxc-entry-path "entry title" username)))

;; Run one keepassxc-cli command and answer `(status . output)`.  The runner is
;; injected, so the module does not know how a process is started and a test
;; supplies a scripted one.  A runner that cannot start keepassxc-cli may answer
;; status 127.
;; The two attributes a credential needs, one per line in this order.  The
;; option list is a value so the deep call below stays readable.
(define %keepassxc-show-options
  (list "show" "-q" "-s" "-a" "UserName" "-a" "Password"))

(define (keepassxc-run runner mode arguments stdin)
  (let ((result (runner mode arguments stdin)))
    (unless (and (pair? result) (integer? (car result)) (string? (cdr result)))
      (refuse 'keepassxc-run
              "a KeePassXC runner answers (status . output), not ~s" result))
    result))

;; The database password is one line, and the thunk is called once per command.
;; A password with a newline would be read as two answers by keepassxc-cli, so it
;; is refused before the process starts.  `#f' means the database has no
;; password; the command then carries `--no-password'.
(define (keepassxc-unlock procedure password)
  (if password
    (let ((value (password)))
      (unless (and (string? value) (not (string-null? value))
                (not (string-contains value "\n"))
                (not (string-contains value "\r")))
        (refuse procedure
                "the KeePassXC password command did not answer one non-empty line"))
      value)
    #f))

(define (keepassxc-options master key-file)
  (append (if key-file (list "-k" key-file) '())
          (if master '() (list "--no-password"))))

;; Options come before the database and the entry, so a path that starts with a
;; dash is still a value and not a second option.
(define (keepassxc-command master key-file options positional)
  (append options (keepassxc-options master key-file) positional))

(define (keepassxc-read-stdin master)
  (and master (string-append master "\n")))

(define (keepassxc-write-stdin master secret)
  (string-append (if master (string-append master "\n") "") secret "\n"))

;; `keepassxc-cli ls -R -f` prints one relative path per line and a group with a
;; trailing slash.  A group is not an entry, and an empty line is not one either.
(define (keepassxc-list-output->entries output)
  "Return the entry paths in `keepassxc-cli ls -R -f`'s OUTPUT.

The paths are relative to the group the command listed.  A line that ends in
@code{/} names a group, not an entry; an empty line is not an entry.
"
  (filter-map (lambda (line)
                (let ((name (if (string-suffix? "\r" line)
                              (string-drop-right line 1)
                              line)))
                  (and (not (string-null? name))
                    (not (string-suffix? "/" name))
                    ;; `keepassxc-cli` prints `[empty]` for a group with no
                    ;; entries or children.  It is a sentence, not an entry.
                    (not (string=? name "[empty]"))
                    name)))
              (string-split output #\newline)))

;; `show -a UserName -a Password` prints the two attributes one per line in the
;; order asked.  An empty user name falls back to the entry title; an empty
;; secret or a third non-empty line is a refusal, because a credential is one
;; line each and a password with a newline cannot be filled safely.
(define (keepassxc-attributes output entry)
  "Return `(username . secret)` from one `show -a UserName -a Password` OUTPUT.

ENTRY names the entry in a refusal.  The two attributes are one line each in the
order asked.  An empty user name falls back to the entry title.
"
  (let* ((lines (map (lambda (line)
                       (if (string-suffix? "\r" line)
                         (string-drop-right line 1)
                         line))
                     (string-split output #\newline)))
         (username (and (pair? lines) (car lines)))
         (secret (and (pair? lines) (pair? (cdr lines)) (cadr lines)))
         (extra (if (pair? lines) (drop lines 2) '())))
    (when (any (lambda (line) (not (string-null? line))) extra)
      (refuse 'keepassxc-attributes
              "the KeePassXC entry ~a has an attribute that is not one line" entry))
    (unless (and secret (not (string-null? secret)))
      (refuse 'keepassxc-attributes "the KeePassXC entry ~a has no password" entry))
    (let* ((username (if (and username (not (string-null? username)))
                       username
                       (basename entry))))
      (unless (and username (not (string-null? username)))
        (refuse 'keepassxc-attributes "the KeePassXC entry ~a has no user name" entry))
      (cons username secret))))

;; A new origin needs its group path, and `keepassxc-cli add` does not create
;; groups.  `mkdir` creates one level and needs its parent, so the prefixes are
;; made in order: `web`, `web/https`, `web/https/example.com`.  A group that is
;; already there answers status 1; that is not an error.  A locked database also
;; answers status 1 here, and the `add` or `edit` that follows reports it with
;; its own sentence.
(define (keepassxc-group-prefixes root)
  (let loop ((parts (string-split root #\/)) (prefix "") (result '()))
    (if (null? parts)
      (reverse result)
      (let ((next (if (string-null? prefix)
                    (car parts)
                    (string-append prefix "/" (car parts)))))
        (loop (cdr parts) next (cons next result))))))

(define (keepassxc-ensure-groups runner database master key-file root)
  (for-each
   (lambda (group)
     (let ((answer (keepassxc-run runner 'write
                                  (keepassxc-command master key-file
                                                     (list "mkdir" "-q")
                                                     (list database group))
                                  (keepassxc-read-stdin master))))
       (unless (or (zero? (car answer)) (= (car answer) 1))
         (if (= (car answer) 127)
           (refuse 'keepassxc-save "the keepassxc-cli executable was not found")
           (refuse 'keepassxc-save
                   "the KeePassXC database could not create the group ~a (status ~a)"
                   group (car answer))))))
   (keepassxc-group-prefixes root)))

(define (keepassxc-refusal procedure path status)
  (if (= status 127)
    (refuse procedure "the keepassxc-cli executable was not found")
    (refuse procedure
            (string-append "the KeePassXC database could not read ~a (status ~a); "
                           "it may be locked or the entry may be gone")
            path status)))

(define (keepassxc-list runner database password key-file origin)
  (let* ((canonical (or (url-origin origin)
                      (refuse 'keepassxc-list "~s is not an http or https origin" origin)))
         (root (credential-root 'keepassxc-list "KeePassXC" canonical))
         (master (keepassxc-unlock 'keepassxc-list password))
         (answer (keepassxc-run runner 'read
                                (keepassxc-command master key-file
                                                   (list "ls" "-R" "-f" "-q")
                                                   (list database root))
                                (keepassxc-read-stdin master)))
         (status (car answer))
         (output (cdr answer)))
    (cond
      [(zero? status)
       (sort (map (lambda (relative)
                    (let* ((entry (string-append root "/" relative))
                           (shown (keepassxc-run runner 'read
                                                 (keepassxc-command master key-file
                                                                    %keepassxc-show-options
                                                                    (list database entry))
                                                 (keepassxc-read-stdin master))))
                      (unless (zero? (car shown))
                        (keepassxc-refusal 'keepassxc-list entry (car shown)))
                      (let ((parsed (keepassxc-attributes (cdr shown) entry)))
                        (%make-credential canonical (car parsed) (cdr parsed) entry))))
                  (keepassxc-list-output->entries output))
             (lambda (left right)
               (string<? (credential-username left) (credential-username right))))]
      ;; A missing group is status 1 with no output, or a sentence on stdout that
      ;; says the group was not found.  A locked database keeps its status.
      [(and (= status 1) (string-null? (string-trim-both output))) '()]
      [(string-contains output "not found") '()]
      [else (keepassxc-refusal 'keepassxc-list root status)])))

;; `show -a Title` is the existence test: it reads one public attribute and does
;; not put the secret in the output.  Status 1 is "no such entry"; any other
;; non-zero status is a refusal, so a locked database is not mistaken for a new
;; entry and then reported as a failed add.
(define (keepassxc-exists? runner database master key-file entry)
  (let ((answer (keepassxc-run runner 'read
                               (keepassxc-command master key-file
                                                  (list "show" "-q" "-a" "Title")
                                                  (list database entry))
                               (keepassxc-read-stdin master))))
    (cond
      [(zero? (car answer)) #t]
      [(= (car answer) 1) #f]
      [else (keepassxc-refusal 'keepassxc-save entry (car answer))])))

(define (keepassxc-save runner database password key-file credential)
  (let* ((origin (credential-origin credential))
         (username (credential-username credential))
         (entry (keepassxc-entry-path origin username))
         (master (keepassxc-unlock 'keepassxc-save password))
         (exists? (keepassxc-exists? runner database master key-file entry))
         (command (if exists? "edit" "add")))
    (unless exists?
      (keepassxc-ensure-groups runner database master key-file
                               (credential-root 'keepassxc-save "KeePassXC" origin)))
    (let* ((answer (keepassxc-run runner 'write
                                  (keepassxc-command master key-file
                                                     (list command "-q" "-u" username
                                                           "--url" origin "-p")
                                                     (list database entry))
                                  (keepassxc-write-stdin master
                                                         (credential-secret credential))))
           (status (car answer)))
      (unless (zero? status)
        (if (= status 127)
          (refuse 'keepassxc-save "the keepassxc-cli executable was not found")
          (refuse 'keepassxc-save
                  "the KeePassXC database refused ~a (status ~a); it may be locked"
                  entry status)))
      (%make-credential origin username (credential-secret credential) entry))))

(define* (make-keepassxc-backend runner database #:key (password #f) (key-file #f))
  "Return a password backend over a KeePassXC database, using RUNNER for every command.

RUNNER is called as @code{(runner MODE ARGUMENTS STDIN)} and answers
@code{(STATUS . OUTPUT)}; it supplies the @code{keepassxc-cli} executable.
DATABASE is the @code{.kdbx} path.  PASSWORD is a thunk that answers the
database password, or @code{#f} for a database with no password; the answer goes
to standard input, never to an argument.  KEY-FILE is an optional key-file path,
passed as @code{-k}.  A database with neither a password nor a key file is
opened with @code{--no-password}.

The entries live under the same @code{web/SCHEME/HOST[:PORT]} group the `pass`
adapter uses, and the entry title is the cleaned user name.  A save updates an
existing entry with @code{edit} and creates a new one with @code{add}, making
the group path with @code{mkdir} first; both put the database password and the
entry secret on standard input.  A missing
@code{keepassxc-cli}, a locked database and a missing entry are named refusals.
"
  (unless (procedure? runner)
    (refuse 'make-keepassxc-backend "a KeePassXC runner is a procedure, not ~s" runner))
  (unless (and (string? database) (not (string-null? database)))
    (refuse 'make-keepassxc-backend
            "a KeePassXC database is a non-empty path, not ~s" database))
  (when password
    (unless (procedure? password)
      (refuse 'make-keepassxc-backend
              "a KeePassXC password is a thunk or #f, not ~s" password)))
  (when key-file
    (unless (and (string? key-file) (not (string-null? key-file)))
      (refuse 'make-keepassxc-backend
              "a KeePassXC key file is a non-empty path or #f, not ~s" key-file)))
  (%make-password-backend
   "keepassxc"
   (lambda (origin) (keepassxc-list runner database password key-file origin))
   (lambda (credential) (keepassxc-save runner database password key-file credential))))

;; ====== The 1Password backend ======

;; 1Password is a hosted vault behind the `op` CLI.  The adapter keeps the same
;; origin key as the other backends: a login belongs to one canonical origin and
;; one user name, and it is stored as a Login item whose website URL is that
;; origin.  `op` handles sign-in itself -- the desktop app integration, a service
;; account token in the environment or an `op signin` session -- so the adapter
;; never reads or stores a 1Password account password.
;;
;; A secret must not be visible in a process list.  `op item create` and
;; `op item edit` accept an item JSON template on standard input, so the item's
;; password is written to the pipe and never to an argument.  `op item create -`
;; is the documented stdin form; `op item edit ITEM` reads the piped item JSON.
;; The adapter lists login items, gets each item's fields, filters by the
;; canonical website origin and sorts by user name.  The item ID is the
;; credential's backend name.

(define %onepassword-json-failure (list 'failure))

(define (onepassword-json procedure text subject)
  (let ((datum (catch #t
                      (lambda () (json->scm (open-input-string text)))
                      (lambda arguments %onepassword-json-failure))))
    (if (eq? datum %onepassword-json-failure)
      (refuse procedure "the 1Password CLI answered ~a with invalid JSON" subject)
      datum)))

(define (onepassword-json-object? value)
  (and (list? value) (every pair? value)))

(define (onepassword-run runner mode arguments stdin)
  (let ((result (runner mode arguments stdin)))
    (unless (and (pair? result) (integer? (car result)) (string? (cdr result)))
      (refuse 'onepassword-run
              "a 1Password runner answers (status . output), not ~s" result))
    result))

(define (onepassword-read-refusal procedure subject status)
  (if (= status 127)
    (refuse procedure "the op executable was not found")
    (refuse procedure
            (string-append "the 1Password CLI could not read ~a (status ~a); "
                           "it may be locked or not signed in")
            subject status)))

(define (onepassword-write-refusal procedure status)
  (if (= status 127)
    (refuse procedure "the op executable was not found")
    (refuse procedure
            (string-append "the 1Password CLI refused to save the login "
                           "(status ~a); it may be locked or not signed in")
            status)))

(define (onepassword-vault-args vault)
  (if vault (list "--vault" vault) '()))

(define (onepassword-item-fields item)
  (let ((fields (assoc-ref item "fields")))
    (if (vector? fields) (vector->list fields) '())))

(define (onepassword-field-with-id? field id)
  (equal? (assoc-ref field "id") id))

(define (onepassword-field-purpose? field purpose)
  (equal? (assoc-ref field "purpose") purpose))

;; Built-in login fields have a purpose; a field with the matching id is the
;; fallback for a template or an older item that omitted the purpose.
(define (onepassword-field item id purpose)
  (or (find (lambda (field)
              (and (onepassword-json-object? field)
                (onepassword-field-purpose? field purpose)))
            (onepassword-item-fields item))
      (find (lambda (field)
              (and (onepassword-json-object? field)
                (onepassword-field-with-id? field id)))
            (onepassword-item-fields item))))

(define (onepassword-field-value item id purpose)
  (let* ((field (onepassword-field item id purpose))
         (value (and field (assoc-ref field "value"))))
    (and (string? value) (not (string-null? value))
      (not (string-contains value "\n"))
      (not (string-contains value "\r"))
      value)))

;; An item can carry its websites in the top-level `urls` array or in a
;; built-in `website` URL field.  Both shapes name the same origin, so a login
;; saved by anansi or in the 1Password app matches either way.  The item list
;; summary carries the `urls` array too, which lets the adapter skip an item
;; whose summary already names another site before reading its fields.
(define (onepassword-url-hrefs item)
  (let ((urls (assoc-ref item "urls")))
    (if (vector? urls)
      (filter-map (lambda (entry)
                    (and (onepassword-json-object? entry)
                      (let ((href (assoc-ref entry "href")))
                        (and (string? href) href))))
                  (vector->list urls))
      '())))

(define (onepassword-extra-url-hrefs item)
  (filter-map (lambda (field)
                (and (onepassword-json-object? field)
                  (equal? (assoc-ref field "type") "URL")
                  (let ((id (assoc-ref field "id"))
                        (label (assoc-ref field "label"))
                        (value (assoc-ref field "value")))
                    (and (or (equal? id "website")
                           (and (string? label) (string-ci=? label "website")))
                      (string? value) value))))
              (onepassword-item-fields item)))

(define (onepassword-hrefs-match? hrefs canonical)
  (any (lambda (href)
         (let ((origin (url-origin href)))
           (and origin (string=? origin canonical))))
       hrefs))

(define (onepassword-item-origin? item canonical)
  (onepassword-hrefs-match? (append (onepassword-url-hrefs item)
                                   (onepassword-extra-url-hrefs item))
                             canonical))

;; A summary with no URLs is read in full: older or minimal list output may omit
;; them.  A summary that names URLs for another site cannot match.
(define (onepassword-summary-skip? entry canonical)
  (let ((hrefs (onepassword-url-hrefs entry)))
    (and (pair? hrefs) (not (onepassword-hrefs-match? hrefs canonical)))))

(define (onepassword-list-entries text)
  (let ((datum (onepassword-json 'onepassword-list text "the item list")))
    (unless (vector? datum)
      (refuse 'onepassword-list
              "the 1Password CLI answered the item list with JSON that is not a list"))
    (map (lambda (entry)
           (let ((id (and (onepassword-json-object? entry)
                       (assoc-ref entry "id"))))
             (unless (and (string? id) (not (string-null? id)))
               (refuse 'onepassword-list
                       "the 1Password CLI answered an item list entry without an id"))
             entry))
         (vector->list datum))))

(define (onepassword-item object-text id)
  (let ((datum (onepassword-json 'onepassword-list object-text
                                 (format #f "item ~a" id))))
    (unless (onepassword-json-object? datum)
      (refuse 'onepassword-list
              "the 1Password CLI answered item ~a with JSON that is not an object"
              id))
    datum))

(define (onepassword-canonical procedure origin)
  (or (url-origin origin)
    (refuse procedure "~s is not an http or https origin" origin)))

;; Return `(ID . ITEM)` pairs for every login item whose website matches CANONICAL.
;; The item list supplies the IDs and their summary URLs; each non-skipped item's
;; JSON supplies its fields and URLs.
(define (onepassword-items runner vault canonical)
  (let* ((list-args (append (list "item" "list" "--categories" "login"
                                  "--format" "json")
                            (onepassword-vault-args vault)))
         (answer (onepassword-run runner 'read list-args #f))
         (status (car answer)))
    (unless (zero? status)
      (onepassword-read-refusal 'onepassword-list "the login items" status))
    (filter (lambda (entry)
              (onepassword-item-origin? (cdr entry) canonical))
            (filter-map (lambda (entry)
                          (let ((id (assoc-ref entry "id")))
                            (and (not (onepassword-summary-skip? entry canonical))
                              (let* ((args (append
                                           (list "item" "get" id "--format" "json")
                                           (onepassword-vault-args vault)))
                                     (shown (onepassword-run runner 'read args #f)))
                                (unless (zero? (car shown))
                                  (onepassword-read-refusal
                                   'onepassword-list
                                   (format #f "item ~a" id)
                                   (car shown)))
                                (cons id (onepassword-item (cdr shown) id))))))
                        (onepassword-list-entries (cdr answer))))))

(define (onepassword-list runner vault origin)
  (let* ((canonical (onepassword-canonical 'onepassword-list origin))
         (items (onepassword-items runner vault canonical)))
    (sort (filter-map (lambda (entry)
                        (let ((username (onepassword-field-value
                                         (cdr entry) "username" "USERNAME"))
                              (secret (onepassword-field-value
                                       (cdr entry) "password" "PASSWORD")))
                          (and username secret
                            (%make-credential canonical username secret (car entry)))))
                      items)
          (lambda (left right)
            (string<? (credential-username left) (credential-username right))))))

(define (onepassword-json-set object key value)
  (if (assoc key object)
    (map (lambda (pair)
           (if (and (pair? pair) (equal? (car pair) key))
             (cons key value)
             pair))
         object)
    (append object (list (cons key value)))))

(define (onepassword-field-predicate id purpose)
  (lambda (field)
    (and (onepassword-json-object? field)
      (or (onepassword-field-purpose? field purpose)
        (onepassword-field-with-id? field id)))))

(define (onepassword-update-field fields id purpose type label value)
  (let* ((entries (if (vector? fields) (vector->list fields) '()))
         (predicate (onepassword-field-predicate id purpose))
         (found? (any predicate entries))
         (new-field (list (cons "id" id)
                          (cons "type" type)
                          (cons "purpose" purpose)
                          (cons "label" label)
                          (cons "value" value)))
         (next (if found?
                 (map (lambda (field)
                        (if (and (onepassword-json-object? field)
                              (predicate field))
                          (onepassword-json-set field "value" value)
                          field))
                      entries)
                 (append entries (list new-field)))))
    (list->vector next)))

(define (onepassword-edited-item item username secret)
  (let* ((fields (onepassword-update-field
                  (assoc-ref item "fields")
                  "username" "USERNAME" "STRING" "username" username))
         (fields (onepassword-update-field
                  fields "password" "PASSWORD" "CONCEALED" "password" secret)))
    (onepassword-json-set item "fields" fields)))

(define (onepassword-create-template origin username secret)
  (scm->json-string
   (list (cons "title" (format #f "~a (~a)" origin username))
         (cons "category" "LOGIN")
         (cons "fields"
               (vector
                (list (cons "id" "username")
                      (cons "type" "STRING")
                      (cons "purpose" "USERNAME")
                      (cons "label" "username")
                      (cons "value" username))
                (list (cons "id" "password")
                      (cons "type" "CONCEALED")
                      (cons "purpose" "PASSWORD")
                      (cons "label" "password")
                      (cons "value" secret))
                (list (cons "id" "notesPlain")
                      (cons "type" "STRING")
                      (cons "purpose" "NOTES")
                      (cons "label" "notesPlain")
                      (cons "value" "")))))))

(define (onepassword-save runner vault credential)
  (let* ((origin (onepassword-canonical 'onepassword-save
                                        (credential-origin credential)))
         (username (credential-username credential))
         (secret (credential-secret credential))
         (matches (onepassword-items runner vault origin))
         (existing (find (lambda (entry)
                           (equal? (onepassword-field-value
                                    (cdr entry) "username" "USERNAME")
                                   username))
                         matches)))
    (if existing
      (let* ((id (car existing))
             (edited (onepassword-edited-item (cdr existing) username secret))
             (args (append (list "item" "edit" id)
                           (onepassword-vault-args vault)))
             (answer (onepassword-run runner 'write-read args
                                      (scm->json-string edited))))
        (unless (zero? (car answer))
          (onepassword-write-refusal 'onepassword-save (car answer)))
        (%make-credential origin username secret id))
      (let* ((args (append (list "item" "create" "--format" "json"
                                 "--url" origin)
                           (onepassword-vault-args vault)
                           (list "-")))
             (answer (onepassword-run runner 'write-read args
                                      (onepassword-create-template
                                       origin username secret))))
        (unless (zero? (car answer))
          (onepassword-write-refusal 'onepassword-save (car answer)))
        (let* ((created (onepassword-json 'onepassword-save (cdr answer)
                                          "the created item"))
               (id (and (onepassword-json-object? created)
                     (assoc-ref created "id"))))
          (unless (and (string? id) (not (string-null? id)))
            (refuse 'onepassword-save
                    "the 1Password CLI did not answer the new item's id"))
          (%make-credential origin username secret id))))))

(define* (make-onepassword-backend runner #:key (vault #f))
  "Return a password backend over 1Password, using RUNNER for every command.

RUNNER is called as @code{(runner MODE ARGUMENTS STDIN)} and answers
@code{(STATUS . OUTPUT)}; it supplies the @code{op} executable.  MODE is
@code{read} for `op item list` and `op item get`, and @code{write-read} for
`op item create` and `op item edit`, which write an item JSON template on
standard input and answer with the command's output.  VAULT is an optional vault
name or ID; @code{#f} lets `op` use the account's default vault.

LIST reads `op item list --categories login --format json`, gets each login
item, keeps the items whose website matches the canonical origin, and answers
their credentials sorted by user name.  Each credential's name is the 1Password
item ID.  SAVE updates the existing item for the same origin and user name, or
creates a new Login item with the origin as its website; both send the item JSON
template on standard input, never the secret in an argument.  `op` handles
sign-in itself, so a missing executable, a locked account and a signed-out CLI
are named refusals.
"
  (unless (procedure? runner)
    (refuse 'make-onepassword-backend "a 1Password runner is a procedure, not ~s"
            runner))
  (when vault
    (unless (and (string? vault) (not (string-null? vault)))
      (refuse 'make-onepassword-backend
              "a 1Password vault is a non-empty string or #f, not ~s" vault)))
  (%make-password-backend
   "onepassword"
   (lambda (origin) (onepassword-list runner vault origin))
   (lambda (credential) (onepassword-save runner vault credential))))

;; ====== Filling and reading the page ======

;; A JSON string is a JavaScript string literal, so a value that contains a
;; quote cannot end the literal early.  This is the one reason the password
;; module imports `(json)'.
(define (js-string value)
  (scm->json-string value))

;; The selectors are deliberately conservative: the standard autocomplete
;; tokens, an email input, and the common name/id hints.  A page with several
;; forms gets the first matching pair; a page with none gets a sentence, not a
;; guess at a field that is not a login.
(define %user-selector
  (string-append
   "input[autocomplete=\"username\"],input[type=\"email\"],"
   "input[name*=\"user\" i],input[id*=\"user\" i]"))

(define %password-selector
  "input[type=\"password\"]")

(define* (script-prologue #:optional (missing "'no-login-form'"))
  (string-append
   "(function(){"
   "const user=document.querySelector(" (js-string %user-selector) ");"
   "const pass=document.querySelector(" (js-string %password-selector) ");"
   "if(!user||!pass){return " missing ";}"))

(define (credential-fill-script credential)
  "Return the JavaScript expression that fills CREDENTIAL's login form.

The script finds the username and password inputs, sets both values through the
input prototype's native setter (so a framework's model sees the change), and
dispatches @code{input} and @code{change}.  It returns @code{filled} on success or
@code{no-login-form} when the page has no pair.  It never submits the form: a
person decides when to sign in.
"
  (unless (credential? credential)
    (refuse 'credential-fill-script "a credential is expected here, not ~s" credential))
  (string-append
   (script-prologue)
   "const set=function(element,value){"
   "const setter=Object.getOwnPropertyDescriptor("
   "window.HTMLInputElement.prototype,'value').set;"
   "setter.call(element,value);"
   "element.dispatchEvent(new Event('input',{bubbles:true}));"
   "element.dispatchEvent(new Event('change',{bubbles:true}));};"
   "set(user," (js-string (credential-username credential)) ");"
   "set(pass," (js-string (credential-secret credential)) ");"
   "return 'filled';})()"))

(define (credential-extract-script)
  "Return the JavaScript expression that reads a login form's two values.

The answer is a JSON string: @code{{\"username\":...,\"password\":...}} on a form,
or @code{{\"error\":\"no-login-form\"}} when the page has no pair.  The session
parses it and refuses an empty or missing value before the backend is called.
"
  (string-append
   (script-prologue "JSON.stringify({error:'no-login-form'})")
   "return JSON.stringify({username:user.value,password:pass.value});})()"))

(define (parse-form-extraction text)
  "Return `(username . password)` from EXTRACT-SCRIPT's TEXT, or raise `password-error'.

A missing form, a value that is not a string, or an empty value is refused by
name.  The parser accepts only the object the script builds; a page cannot smuggle
a second field into the answer.
"
  (unless (string? text)
    (refuse 'parse-form-extraction "a form extraction is a JSON string, not ~s" text))
  (let ((datum (catch #t
                      (lambda () (json->scm (open-input-string text)))
                      (lambda arguments #f))))
    (unless (list? datum)
      (refuse 'parse-form-extraction "the form extraction is not a JSON object"))
    (let ((error (assoc-ref datum "error"))
          (username (assoc-ref datum "username"))
          (password (assoc-ref datum "password")))
      (when error
        (if (equal? error "no-login-form")
          (refuse 'parse-form-extraction
                  "the page has no username and password form to save")
          (refuse 'parse-form-extraction "the page refused the form read")))
      (check-line 'parse-form-extraction "username" username)
      (check-line 'parse-form-extraction "secret" password)
      (cons username password))))
