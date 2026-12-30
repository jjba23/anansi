;; anansi -- the password manager's model, spec for `(anansi password)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec for M5-03's engine-neutral half: a credential keyed by origin, a
;; backend that lists and saves, the `pass` convention, and the two page scripts
;; the session evaluates.  The backend and the process runner are both fake here:
;; the test proves the contract the session relies on, without a password store
;; on the machine or a page in an engine.

(define-module (veritas unit password)
  #:use-module (veritas veritas)
  #:use-module (anansi password)
  #:use-module (ice-9 textual-ports)
  #:use-module (json)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; A fake `pass` process.  It records every (mode arguments stdin) call in a
;; vector, answers a scripted store, and can be made to fail with a status.
(define* (make-pass-script #:key (show "s3cret\nusername: alice\n")
                           (ls "web/https/example.com\n├── alice\n└── bob\n")
                           (status 0)
                           (save-status 0))
  (let ((calls (vector '())))
    (cons
     (lambda (mode arguments stdin)
       (vector-set! calls 0 (cons (list mode arguments stdin) (vector-ref calls 0)))
       (cond
         [(equal? (first arguments) "mkdir") (cons mkdir-status "")]
         [(eq? mode 'write) (cons save-status "")]
         [(equal? (first arguments) "ls") (cons status ls)]
         [(equal? (first arguments) "show")
          ;; `tree` prints a subdirectory as a name, so the fake answers the
          ;; way `pass show` does for one: status 1 with nothing on stdout.
          (if (string-contains (second arguments) "sub")
            (cons 1 "")
            (cons status (if (string-contains (second arguments) "bob")
                           "bobpass\nusername: bob\n"
                           show)))]
         [else (cons 1 "")]))
     (lambda () (reverse (vector-ref calls 0))))))

(define (script-runner script)
  (car script))

(define (script-calls script)
  ((cdr script)))

;; The save's own command, not the `mkdir` calls that prepare its group path.
(define (save-call script)
  (find (lambda (call)
          (and (eq? (car call) 'write)
            (member (first (cadr call)) '("add" "edit"))))
        (script-calls script)))

;; A fake `keepassxc-cli` process.  It records every (mode arguments stdin) call,
;; answers a scripted database, and can be made to fail.  No daemon and no
;; database are involved: the runner is the whole boundary.
(define* (make-keepassxc-script #:key
                                (ls "alice\nbob\nsub/\nsub/carol\n")
                                (attributes "alice\ns3cret\n")
                                (exists? #f)
                                (status 0)
                                (save-status 0)
                                (mkdir-status 0))
  (let ((calls (vector '())))
    (cons
     (lambda (mode arguments stdin)
       (vector-set! calls 0 (cons (list mode arguments stdin) (vector-ref calls 0)))
       (cond
         [(equal? (first arguments) "mkdir") (cons mkdir-status "")]
         [(eq? mode 'write) (cons save-status "")]
         [(equal? (first arguments) "ls") (cons status ls)]
         [(and (equal? (first arguments) "show")
            (member "Title" arguments))
          (cons (if exists? 0 1) (if exists? "alice\n" ""))]
         [(equal? (first arguments) "show")
          (cons status
                (cond
                  [(string-contains (last arguments) "bob") "bob\nbobpass\n"]
                  [(string-contains (last arguments) "carol") "carol\ncarolpass\n"]
                  [else attributes]))]
         [else (cons 1 "")]))
     (lambda () (reverse (vector-ref calls 0))))))

;; A fake `op' CLI process.  It records every (mode arguments stdin) call,
;; answers a scripted 1Password vault and can fail with a status.  The item JSON
;; shapes follow `op item get --format json': fields have a purpose, and the
;; website is in the top-level `urls` array.
(define* (op-login-item id origin username password
                        #:key (title id) (note "keep me"))
  (scm->json-string
   (list (cons "id" id)
         (cons "title" title)
         (cons "category" "LOGIN")
         (cons "urls"
               (vector (list (cons "label" "website")
                             (cons "primary" #t)
                             (cons "href" origin))))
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
                      (cons "value" password))
                (list (cons "id" "notesPlain")
                      (cons "type" "STRING")
                      (cons "purpose" "NOTES")
                      (cons "label" "notesPlain")
                      (cons "value" note)))))))

(define (op-item-list-json items)
  (scm->json-string
   (list->vector
    (map (lambda (entry)
           (let* ((id (car entry))
                  (item (catch #t
                               (lambda ()
                                 (json->scm (open-input-string (cdr entry))))
                               (lambda arguments #f))))
             (if (and (list? item) (assoc-ref item "urls"))
               (list (cons "id" id)
                     (cons "title" (assoc-ref item "title"))
                     (cons "urls" (assoc-ref item "urls")))
               (list (cons "id" id) (cons "title" id)))))
         items))))

(define* (make-onepassword-script
          #:key
          (items (list
                  (cons "item-alice"
                        (op-login-item "item-alice"
                                       "https://example.com/login"
                                       "alice" "alicepass"
                                       #:note "alice note"))
                  (cons "item-bob"
                        (op-login-item "item-bob"
                                       "https://example.com/account"
                                       "bob" "bobpass"))
                  (cons "item-other"
                        (op-login-item "item-other"
                                       "https://other.example/"
                                       "alice" "otherpass"))
                  (cons "item-http"
                        (op-login-item "item-http"
                                       "http://example.com/"
                                       "alice" "httppass"))))
          (list-status 0)
          (list-json #f)
          (get-status 0)
          (save-status 0)
          (save-output "{\"id\":\"item-new\"}"))
  (let ((calls (vector '())))
    (cons
     (lambda (mode arguments stdin)
       (vector-set! calls 0 (cons (list mode arguments stdin)
                                  (vector-ref calls 0)))
       (if (not (and (pair? arguments) (equal? (first arguments) "item")))
         (cons 1 "")
         (let ((verb (and (pair? (cdr arguments)) (second arguments))))
           (cond
             [(equal? verb "list")
              (cons list-status (or list-json (op-item-list-json items)))]
             [(equal? verb "get")
              (let ((id (third arguments)))
                (cons get-status (or (and id (assoc-ref items id)) "")))]
             [(equal? verb "create") (cons save-status save-output)]
             [(equal? verb "edit") (cons save-status "")]
             [else (cons 1 "")]))))
     (lambda () (reverse (vector-ref calls 0))))))

(define (op-call script verb)
  (find (lambda (call)
          (and (equal? (first (cadr call)) "item")
            (equal? (second (cadr call)) verb)))
        (script-calls script)))

(define (op-field-value-in text id)
  (let* ((object (json->scm (open-input-string text)))
         (fields (assoc-ref object "fields"))
         (field (find (lambda (candidate)
                        (and (pair? candidate)
                          (equal? (assoc-ref candidate "id") id)))
                      (vector->list fields))))
    (and field (assoc-ref field "value"))))

;; The sentence a `password-error' names, or #f when THUNK raised none.
(define (password-refusal-message thunk)
  (catch 'password-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

(define password-suite
  (suite
    "the password manager's model (M5-03)"
    (test "a credential canonicalises its origin and keeps one non-empty line each"
      (let ((credential (make-credential #:origin "https://Example.COM/login?q=1"
                                         #:username "alice"
                                         #:secret "s3cret")))
        (assert-equal #:expect "https://example.com"
          #:got (credential-origin credential)
          #:name "the origin drops the path, query and case")
        (assert-equal #:expect "web/https/example.com/alice"
          #:got (credential-name credential)
          #:name "the default name is the pass entry path")
        (assert-true (credential-same-origin? credential "https://example.com/other")
          #:name "another path on the same origin is the same credential site")
        (assert-false (credential-same-origin? credential "https://other.example/")
          #:name "and another origin is not")))

    (test "a credential refuses a bad origin, an empty value and a newline"
      (assert-matches #:pattern (make-regexp "not an http or https origin")
        #:got (password-refusal-message
               (lambda () (make-credential #:origin "file:///tmp/x"
                                           #:username "alice" #:secret "s")))
        #:name "a file URL is not a login site")
      (assert-matches #:pattern (make-regexp "one non-empty line")
        #:got (password-refusal-message
               (lambda () (make-credential #:origin "https://example.com"
                                           #:username "" #:secret "s")))
        #:name "an empty user name is refused")
      (assert-matches #:pattern (make-regexp "one non-empty line")
        #:got (password-refusal-message
               (lambda () (make-credential #:origin "https://example.com"
                                           #:username "alice" #:secret "a\nb")))
        #:name "a newline cannot split one pass entry into two"))

    (test "the pass path cleans a host and a user name into one segment"
      (assert-equal #:expect "web/https/example.com/alice"
        #:got (pass-entry-path "https://example.com/" "alice")
        #:name "the normal path")
      (assert-equal #:expect "web/https/example.com/a-b"
        #:got (pass-entry-path "https://example.com/" "a/b")
        #:name "a slash in a user name is replaced")
      (assert-matches #:pattern (make-regexp "cannot be . or ..")
        #:got (password-refusal-message
               (lambda () (pass-entry-path "https://example.com/" "..")))
        #:name "a parent name is refused instead of changing the store path"))

    (test "pass ls output reads both Unicode and ASCII trees"
      (assert-equal #:expect '("alice" "bob")
        #:got (pass-list-output->names
               "web/https/example.com\n|-- alice\n`-- bob\n")
        #:name "the C locale's ASCII tree has no decoration left")
      (assert-equal #:expect '("alice" "bob")
        #:got (pass-list-output->names
               "web/https/example.com\n├── alice\n└── bob\n")
        #:name "and the UTF-8 tree still reads"))

    (test "pass ls output keeps a user name that starts with - or +"
      (assert-equal #:expect '("-alice" "+bob")
        #:got (pass-list-output->names
               "web/https/example.com\n|-- -alice\n`-- +bob\n")
        #:name "the ASCII tree's hyphens are drawing, the name's are not")
      (assert-equal #:expect '("+alice" "-bob")
        #:got (pass-list-output->names
               "web/https/example.com\n├── +alice\n└── -bob\n")
        #:name "the Unicode tree keeps them too")
      (assert-equal #:expect '("--weird" "++both")
        #:got (pass-list-output->names
               "web/https/example.com\n├── --weird\n└── ++both\n")
        #:name "a run of them belongs to the name, not to the drawing")
      ;; `pass ls' runs `tree -C', which colors even through a pipe, so the real
      ;; answer wraps every name in SGR codes.  They are drawing, not text.
      (assert-equal #:expect '("-alice" "+bob")
        #:got (pass-list-output->names
               (string-append
                "web/https/example.com\n|-- "
                (string #\x1b) "[00m-alice" (string #\x1b) "[0m\n`-- "
                (string #\x1b) "[00m+bob" (string #\x1b) "[0m\n"))
        #:name "the tree's color codes are drawing, and the name stays whole"))

    (test "the extraction script answers a missing form as JSON"
      (assert-true (and (string-contains (credential-extract-script)
                                         "JSON.stringify({error:'no-login-form'})")
                     #t)
        #:name "the parser receives the object it documents"))

    (test "pass ls output drops a nested entry and a subdirectory"
      (assert-equal #:expect '("sub" "bob")
        #:got (pass-list-output->names
               "web/https/example.com\n├── sub\n│   └── carol\n└── bob\n")
        #:name "the directory's name is the only one a name reader can see")
      (let* ((script (make-pass-script
                      #:ls (string-append "web/https/example.com\n├── sub\n"
                                          "│   └── carol\n└── bob\n")))
             (backend (make-pass-backend (script-runner script))))
        (assert-equal #:expect '("bob")
          #:got (map credential-username
                     ((password-backend-list backend) "https://example.com/"))
          #:name "pass show finds no entry for the subdirectory, so it is skipped")))

    (test "pass ls output keeps leaves and drops tree decoration and directories"
      (assert-equal #:expect '("alice" "bob")
        #:got (pass-list-output->names
               "web/https/example.com\n├── alice\n├── folder/\n└── bob\n")
        #:name "the names are the leaves, in the tree's order"))

    (test "one pass entry's first line is the secret and username: overrides the path"
      (let ((parsed (parse-pass-output "s3cret\nusername: alice\nurl: https://x/\n"
                                       "web/https/x.example/alice")))
        (assert-equal #:expect "s3cret" #:got (car parsed)
          #:name "the secret is the first line")
        (assert-equal #:expect "alice" #:got (cdr parsed)
          #:name "the metadata user name wins over the path"))
      (let ((parsed (parse-pass-output "s3cret\n" "web/https/x.example/bob")))
        (assert-equal #:expect "bob" #:got (cdr parsed)
          #:name "without metadata, the path's last component is the user name"))
      (assert-matches #:pattern (make-regexp "is empty")
        #:got (password-refusal-message
               (lambda () (parse-pass-output "\n" "web/https/x.example/alice")))
        #:name "an empty entry is refused by name"))

    (test "the pass backend lists the scripted store and sorts by user name"
      (let* ((script (make-pass-script))
             (backend (make-pass-backend (script-runner script)))
             (credentials ((password-backend-list backend) "https://example.com/")))
        (assert-equal #:expect '("alice" "bob")
          #:got (map credential-username credentials)
          #:name "both credentials are read, sorted")
        (assert-equal #:expect '("web/https/example.com/alice" "web/https/example.com/bob")
          #:got (map credential-name credentials)
          #:name "each carries its pass path")
        (assert-equal #:expect 3
          #:got (length (script-calls script))
          #:name "one ls and one show per entry were run")))

    (test "a locked or missing store is a named refusal, not a crash"
      (let* ((script (make-pass-script #:status 2 #:show ""))
             (backend (make-pass-backend (script-runner script))))
        (assert-matches #:pattern (make-regexp "could not read .*status 2")
          #:got (password-refusal-message
                 (lambda () ((password-backend-list backend) "https://example.com/")))
          #:name "the status is in the sentence")))

    (test "a host with no pass entries is empty, not a locked store"
      (let* ((script (make-pass-script #:status 1 #:ls ""))
             (backend (make-pass-backend (script-runner script))))
        (assert-equal #:expect '()
          #:got ((password-backend-list backend) "https://example.com/")
          #:name "status 1 with no output is no entries")))

    (test "saving goes through pass insert -m -f with the secret on stdin"
      (let* ((script (make-pass-script))
             (backend (make-pass-backend (script-runner script)))
             (credential (make-credential #:origin "https://example.com/"
                                          #:username "alice" #:secret "s3cret"))
             (saved ((password-backend-save backend) credential))
             (call (car (script-calls script))))
        (assert-equal #:expect 'write #:got (car call)
          #:name "the insert is a write")
        (assert-equal #:expect '("insert" "-m" "-f" "web/https/example.com/alice")
          #:got (cadr call)
          #:name "the adapter passes the subcommand, not a second executable")
        (assert-true (and (string-contains (caddr call) "s3cret") #t)
          #:name "the secret goes to standard input")
        (assert-true (and (string-contains (caddr call) "username: alice") #t)
          #:name "the user name travels as metadata")
        (assert-equal #:expect "web/https/example.com/alice"
          #:got (credential-name saved)
          #:name "the saved credential names its entry")))

    (test "a refused insert keeps its status in the sentence"
      (let* ((script (make-pass-script #:save-status 3))
             (backend (make-pass-backend (script-runner script))))
        (assert-matches #:pattern (make-regexp "status 3")
          #:got (password-refusal-message
                 (lambda () ((password-backend-save backend)
                             (make-credential #:origin "https://example.com/"
                                              #:username "alice" #:secret "s"))))
          #:name "a locked store is reported by status")))

    (test "the KeePassXC backend lists the scripted database and sorts by user name"
      (let* ((script (make-keepassxc-script))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master")))
             (credentials ((password-backend-list backend) "https://example.com/")))
        (assert-equal #:expect '("alice" "bob" "carol")
          #:got (map credential-username credentials)
          #:name "every credential is read, sorted by user name")
        (assert-equal #:expect '("web/https/example.com/alice"
                                 "web/https/example.com/bob"
                                 "web/https/example.com/sub/carol")
          #:got (map credential-name credentials)
          #:name "each carries its KeePassXC entry path")
        (assert-equal #:expect 4
          #:got (length (script-calls script))
          #:name "one ls and one show per entry were run")
        (let ((call (car (script-calls script))))
          (assert-equal #:expect 'read #:got (car call)
            #:name "the listing is a read")
          (assert-equal #:expect '("ls" "-R" "-f" "-q" "/tmp/passwords.kdbx"
                                   "web/https/example.com")
            #:got (cadr call)
            #:name "the adapter passes the subcommand, not a second executable")
          (assert-equal #:expect "master\n" #:got (caddr call)
            #:name "the database password goes to standard input"))
        (assert-false (any (lambda (call) (member "master" (cadr call)))
                           (script-calls script))
          #:name "the database password is never an argument")))

    (test "saving a new KeePassXC entry uses add and puts both passwords on stdin"
      (let* ((script (make-keepassxc-script #:exists? #f))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master")))
             (credential (make-credential #:origin "https://example.com/"
                                          #:username "alice" #:secret "s3cret"))
             (saved ((password-backend-save backend) credential))
             (write-call (save-call script)))
        (assert-equal #:expect '("add" "-q" "-u" "alice" "--url" "https://example.com"
                                 "-p" "/tmp/passwords.kdbx"
                                 "web/https/example.com/alice")
          #:got (cadr write-call)
          #:name "add names the user, the origin and the entry")
        (assert-equal #:expect '("web" "web/https" "web/https/example.com")
          #:got (map (lambda (call) (last (cadr call)))
                     (filter (lambda (call) (equal? (first (cadr call)) "mkdir"))
                             (script-calls script)))
          #:name "the group path is made one level at a time")
        (assert-equal #:expect "master\ns3cret\n" #:got (caddr write-call)
          #:name "the database password and the entry secret are two stdin lines")
        (assert-equal #:expect "web/https/example.com/alice"
          #:got (credential-name saved)
          #:name "the saved credential names its entry")))

    (test "saving an existing KeePassXC entry edits it instead of adding a duplicate"
      (let* ((script (make-keepassxc-script #:exists? #t))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master")))
             (credential (make-credential #:origin "https://example.com/"
                                          #:username "alice" #:secret "s3cret"))
             (saved ((password-backend-save backend) credential))
             (write-call (save-call script)))
        (assert-equal #:expect "edit" #:got (first (cadr write-call))
          #:name "an existing entry is edited")
        (assert-equal #:expect "web/https/example.com/alice"
          #:got (credential-name saved)
          #:name "the saved credential names the same entry")))

    (test "a KeePassXC key-file database passes -k and --no-password"
      (let* ((script (make-keepassxc-script #:exists? #f))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:key-file "/tmp/passwords.key"))
             (credential (make-credential #:origin "https://example.com/"
                                          #:username "alice" #:secret "s3cret"))
             (saved ((password-backend-save backend) credential))
             (calls (script-calls script))
             (exists-call (car calls))
             (write-call (save-call script)))
        (assert-equal #:expect '("show" "-q" "-a" "Title" "-k" "/tmp/passwords.key"
                                 "--no-password" "/tmp/passwords.kdbx"
                                 "web/https/example.com/alice")
          #:got (cadr exists-call)
          #:name "the key file and the no-password flag are arguments")
        (assert-equal #:expect #f #:got (caddr exists-call)
          #:name "a key-file read has no standard input")
        (assert-true (and (member "-k" (cadr write-call))
                       (member "--no-password" (cadr write-call))
                       #t)
          #:name "the write carries the same unlock options")
        (assert-equal #:expect "s3cret\n" #:got (caddr write-call)
          #:name "only the entry secret goes to standard input")
        (assert-equal #:expect "web/https/example.com/alice"
          #:got (credential-name saved)
          #:name "the saved credential names its entry")))

    (test "a locked or missing KeePassXC database is a named refusal, not a crash"
      (let* ((script (make-keepassxc-script #:status 2))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master"))))
        (assert-matches #:pattern (make-regexp "could not read .*status 2")
          #:got (password-refusal-message
                 (lambda () ((password-backend-list backend) "https://example.com/")))
          #:name "the status is in the sentence"))
      (let* ((script (make-keepassxc-script #:status 127))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master"))))
        (assert-matches #:pattern (make-regexp "keepassxc-cli executable was not found")
          #:got (password-refusal-message
                 (lambda () ((password-backend-list backend) "https://example.com/")))
          #:name "a missing executable is its own sentence")))

    (test "an empty KeePassXC group is no entries, not a fake entry"
      (let* ((script (make-keepassxc-script #:ls "[empty]\n"))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master"))))
        (assert-equal #:expect '()
          #:got ((password-backend-list backend) "https://example.com/")
          #:name "the CLI's empty-group sentence is not an entry")
        (assert-equal #:expect 1 #:got (length (script-calls script))
          #:name "no show runs for a group with no entries")))

    (test "a host with no KeePassXC entries is empty, not a locked database"
      (let* ((script (make-keepassxc-script #:status 1 #:ls ""))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master"))))
        (assert-equal #:expect '()
          #:got ((password-backend-list backend) "https://example.com/")
          #:name "status 1 with no output is no entries")))

    (test "a refused KeePassXC save keeps its status in the sentence"
      (let* ((script (make-keepassxc-script #:save-status 3))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master"))))
        (assert-matches #:pattern (make-regexp "status 3")
          #:got (password-refusal-message
                 (lambda () ((password-backend-save backend)
                             (make-credential #:origin "https://example.com/"
                                              #:username "alice" #:secret "s"))))
          #:name "a locked database is reported by status")))

    (test "a KeePassXC group that cannot be created is a named refusal"
      (let* ((script (make-keepassxc-script #:exists? #f #:mkdir-status 2))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master")))
             (credential (make-credential #:origin "https://example.com/"
                                          #:username "alice" #:secret "s3cret")))
        (assert-matches #:pattern (make-regexp "could not create the group web .*status 2")
          #:got (password-refusal-message
                 (lambda () ((password-backend-save backend) credential)))
          #:name "the group failure is named")
        (assert-equal #:expect 2 #:got (length (script-calls script))
          #:name "the existence check and one mkdir ran; no add did")))

    (test "a KeePassXC password command that answers nothing is a refusal"
      (let* ((script (make-keepassxc-script))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () #f))))
        (assert-matches #:pattern (make-regexp "did not answer one non-empty line")
          #:got (password-refusal-message
                 (lambda () ((password-backend-list backend) "https://example.com/")))
          #:name "the adapter does not start a command without a password")))

    (test "an empty KeePassXC user name falls back to the entry title"
      (let* ((script (make-keepassxc-script #:attributes "\ns3cret\n"))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master")))
             (credentials ((password-backend-list backend) "https://example.com/")))
        (assert-equal #:expect '("alice" "bob" "carol")
          #:got (map credential-username credentials)
          #:name "the title supplies the missing user name")))

    (test "a slash in a KeePassXC user name is cleaned from the title, not the login"
      (let* ((script (make-keepassxc-script #:exists? #f))
             (backend (make-keepassxc-backend (script-runner script)
                                              "/tmp/passwords.kdbx"
                                              #:password (lambda () "master")))
             (credential (make-credential #:origin "https://example.com/"
                                          #:username "a/b" #:secret "s3cret"))
             (saved ((password-backend-save backend) credential))
             (write-call (save-call script)))
        (assert-equal #:expect "web/https/example.com/a-b"
          #:got (credential-name saved)
          #:name "the title is one path segment")
        (assert-true (and (member "a/b" (cadr write-call)) #t)
          #:name "the UserName attribute keeps the exact login")))

    (test "the KeePassXC backend refuses a bad runner, database, password and key file"
      (assert-matches #:pattern (make-regexp "runner is a procedure")
        #:got (password-refusal-message
               (lambda () (make-keepassxc-backend #f "/tmp/passwords.kdbx")))
        #:name "the runner is a procedure")
      (assert-matches #:pattern (make-regexp "database is a non-empty path")
        #:got (password-refusal-message
               (lambda () (make-keepassxc-backend (script-runner (make-keepassxc-script))
                                                  "")))
        #:name "the database is a path")
      (assert-matches #:pattern (make-regexp "password is a thunk or #f")
        #:got (password-refusal-message
               (lambda () (make-keepassxc-backend (script-runner (make-keepassxc-script))
                                                  "/tmp/passwords.kdbx"
                                                  #:password "master")))
        #:name "the password is a thunk")
      (assert-matches #:pattern (make-regexp "key file is a non-empty path")
        #:got (password-refusal-message
               (lambda () (make-keepassxc-backend (script-runner (make-keepassxc-script))
                                                  "/tmp/passwords.kdbx"
                                                  #:key-file 3)))
        #:name "the key file is a path"))

    (test "the 1Password backend lists matching logins and sorts by user name"
      (let* ((script (make-onepassword-script))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private"))
             (credentials ((password-backend-list backend)
                           "https://Example.COM/account?next=1")))
        (assert-equal #:expect '("alice" "bob")
          #:got (map credential-username credentials)
          #:name "items for the origin are sorted by user name")
        (assert-equal #:expect '("item-alice" "item-bob")
          #:got (map credential-name credentials)
          #:name "each credential carries its 1Password item ID")
        (assert-equal #:expect '("alicepass" "bobpass")
          #:got (map credential-secret credentials)
          #:name "the password field is read for each item")
        (assert-equal #:expect '("https://example.com" "https://example.com")
          #:got (map credential-origin credentials)
          #:name "every credential carries the canonical origin")
        (assert-equal #:expect 3 #:got (length (script-calls script))
          #:name "the list and one get per matching login summary were run")
        (let ((call (car (script-calls script))))
          (assert-equal #:expect 'read #:got (car call)
            #:name "the listing is a read")
          (assert-equal #:expect '("item" "list" "--categories" "login"
                                  "--format" "json" "--vault" "Private")
            #:got (cadr call)
            #:name "the adapter passes the op subcommand and vault")
          (assert-equal #:expect #f #:got (caddr call)
            #:name "a read has no standard input"))
        (let ((call (cadr (script-calls script))))
          (assert-equal #:expect '("item" "get" "item-alice" "--format" "json"
                                  "--vault" "Private")
            #:got (cadr call)
            #:name "each item is read by its ID in the selected vault"))
        (assert-false (any (lambda (call) (member "alicepass" (cadr call)))
                           (script-calls script))
          #:name "no secret appears in an argument list")))

    (test "the 1Password backend omits --vault when no vault is named"
      (let* ((script (make-onepassword-script #:items '()))
             (backend (make-onepassword-backend (script-runner script))))
        (assert-equal #:expect '()
          #:got ((password-backend-list backend) "https://example.com/")
          #:name "an empty item list is no credentials")
        (assert-equal #:expect '("item" "list" "--categories" "login"
                                "--format" "json")
          #:got (cadr (car (script-calls script)))
          #:name "no vault option is passed, so op uses its default")))

    (test "saving a new 1Password login sends a JSON template on stdin"
      (let* ((script (make-onepassword-script #:items '()))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private"))
             (credential (make-credential #:origin "https://Example.com/login?q=1"
                                          #:username "alice" #:secret "s3cret"))
             (saved ((password-backend-save backend) credential))
             (call (op-call script "create"))
             (args (cadr call))
             (stdin (caddr call)))
        (assert-equal #:expect 'write-read #:got (car call)
          #:name "the create writes stdin and reads the JSON answer")
        (assert-equal #:expect '("item" "create" "--format" "json"
                                "--url" "https://example.com" "--vault" "Private"
                                "-")
          #:got args
          #:name "create names the website and asks for JSON from stdin")
        (assert-false (string-contains (string-join args " ") "s3cret")
          #:name "the secret is absent from the argument list")
        (assert-false (string-contains (string-join args " ") "alice")
          #:name "the user name is absent from the argument list too")
        (assert-equal #:expect "https://example.com (alice)"
          #:got (assoc-ref (json->scm (open-input-string stdin)) "title")
          #:name "the new item's title names its origin and user")
        (assert-equal #:expect "LOGIN"
          #:got (assoc-ref (json->scm (open-input-string stdin)) "category")
          #:name "the template is a Login item")
        (assert-equal #:expect "alice" #:got (op-field-value-in stdin "username")
          #:name "the template carries the user name in its field")
        (assert-equal #:expect "s3cret" #:got (op-field-value-in stdin "password")
          #:name "the template carries the secret on stdin")
        (assert-equal #:expect "item-new" #:got (credential-name saved)
          #:name "the saved credential takes the new item's ID")))

    (test "saving an existing 1Password login edits the item and preserves fields"
      (let* ((script (make-onepassword-script))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private"))
             (credential (make-credential #:origin "https://example.com/other"
                                          #:username "alice" #:secret "new-secret"))
             (saved ((password-backend-save backend) credential))
             (call (op-call script "edit"))
             (args (cadr call))
             (stdin (caddr call))
             (item (json->scm (open-input-string stdin))))
        (assert-equal #:expect 'write-read #:got (car call)
          #:name "the edit writes stdin and reads the command's answer")
        (assert-false (op-call script "create")
          #:name "an existing login is not created a second time")
        (assert-equal #:expect '("item" "edit" "item-alice" "--vault" "Private")
          #:got args
          #:name "edit names the existing item and vault")
        (assert-false (string-contains (string-join args " ") "new-secret")
          #:name "the secret is absent from the argument list")
        (assert-equal #:expect "alice" #:got (op-field-value-in stdin "username")
          #:name "the item JSON keeps the user name")
        (assert-equal #:expect "new-secret" #:got (op-field-value-in stdin "password")
          #:name "the item JSON updates the password")
        (assert-equal #:expect "alice note"
          #:got (op-field-value-in stdin "notesPlain")
          #:name "the item JSON preserves other fields")
        (assert-equal #:expect "item-alice" #:got (assoc-ref item "id")
          #:name "the edit keeps the same item ID")
        (assert-equal #:expect "item-alice" #:got (credential-name saved)
          #:name "the saved credential names the edited item")))

    (test "saving a 1Password login for another user creates a new item"
      (let* ((script (make-onepassword-script))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private"))
             (saved ((password-backend-save backend)
                     (make-credential #:origin "https://example.com/"
                                      #:username "carol" #:secret "carolpass"))))
        (assert-true (and (op-call script "create") #t)
          #:name "no existing item matches the origin and user name")
        (assert-false (op-call script "edit")
          #:name "another user's item is not overwritten")
        (assert-equal #:expect "item-new" #:got (credential-name saved)
          #:name "the new item's ID names the credential")))

    (test "a 1Password login item without a password is not a credential"
      (let* ((script (make-onepassword-script
                      #:items (list
                               (cons "item-empty"
                                     (op-login-item "item-empty"
                                                    "https://example.com/"
                                                    "alice" "")))))
             (backend (make-onepassword-backend (script-runner script))))
        (assert-equal #:expect '()
          #:got ((password-backend-list backend) "https://example.com/")
          #:name "an item without a usable password is skipped")))

    (test "a locked or missing 1Password CLI is a named refusal"
      (let* ((script (make-onepassword-script #:list-status 2))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private")))
        (assert-matches #:pattern (make-regexp "1Password CLI could not read .*status 2")
          #:got (password-refusal-message
                 (lambda () ((password-backend-list backend) "https://example.com/")))
          #:name "the status is in the sentence"))
      (let* ((script (make-onepassword-script #:list-status 127))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private")))
        (assert-matches #:pattern (make-regexp "op executable was not found")
          #:got (password-refusal-message
                 (lambda () ((password-backend-list backend) "https://example.com/")))
          #:name "a missing op is its own sentence"))
      (let* ((script (make-onepassword-script #:save-status 3 #:items '()))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private")))
        (assert-matches #:pattern (make-regexp "refused to save .*status 3")
          #:got (password-refusal-message
                 (lambda () ((password-backend-save backend)
                             (make-credential #:origin "https://example.com/"
                                              #:username "alice" #:secret "s"))))
          #:name "a refused save keeps its status"))
      (let* ((script (make-onepassword-script #:get-status 2))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private")))
        (assert-matches
         #:pattern (make-regexp "could not read item item-alice \\(status 2\\)")
         #:got (password-refusal-message
                (lambda () ((password-backend-list backend) "https://example.com/")))
         #:name "a refused item read names the item and status"))
      (let* ((script (make-onepassword-script #:items '() #:save-output "{}"))
             (backend (make-onepassword-backend (script-runner script)
                                                #:vault "Private")))
        (assert-matches #:pattern (make-regexp "did not answer the new item's id")
          #:got (password-refusal-message
                 (lambda () ((password-backend-save backend)
                             (make-credential #:origin "https://example.com/"
                                              #:username "alice" #:secret "s"))))
          #:name "a create answer without an item ID is refused")))

    (test "a malformed 1Password answer is a named refusal"
      (let* ((script (make-onepassword-script #:list-json "not json"))
             (backend (make-onepassword-backend (script-runner script))))
        (assert-matches #:pattern (make-regexp "item list with invalid JSON")
          #:got (password-refusal-message
                 (lambda () ((password-backend-list backend) "https://example.com/")))
          #:name "a malformed item list is refused"))
      (let* ((script (make-onepassword-script
                      #:items (list (cons "item-bad" "not json"))))
             (backend (make-onepassword-backend (script-runner script))))
        (assert-matches #:pattern (make-regexp "item item-bad with invalid JSON")
          #:got (password-refusal-message
                 (lambda () ((password-backend-list backend) "https://example.com/")))
          #:name "a malformed item is refused by ID")))

    (test "the 1Password backend refuses a bad runner and vault"
      (assert-matches #:pattern (make-regexp "runner is a procedure")
        #:got (password-refusal-message
               (lambda () (make-onepassword-backend #f)))
        #:name "the runner is a procedure")
      (assert-matches #:pattern (make-regexp "vault is a non-empty string or #f")
        #:got (password-refusal-message
               (lambda () (make-onepassword-backend
                           (script-runner (make-onepassword-script))
                           #:vault "")))
        #:name "the vault is a non-empty string when named"))

    (test "the fill script embeds the two values as JSON literals"
      (let* ((credential (make-credential #:origin "https://example.com/"
                                          #:username "a\"b" #:secret "s\\ecret"))
             (script (credential-fill-script credential)))
        (assert-true (and (string-contains script "a\\\"b") #t)
          #:name "a quote in the user name is escaped")
        (assert-true (and (string-contains script "s\\\\ecret") #t)
          #:name "a backslash in the secret is escaped")
        (assert-true (and (string-contains script "no-login-form") #t)
          #:name "the page without a form answers a known value")
        (assert-false (string-contains script "form.submit")
          #:name "the script never submits the form")))

    (test "the extraction parser reads a form and refuses an empty one"
      (let ((pair (parse-form-extraction "{\"username\":\"alice\",\"password\":\"s3cret\"}")))
        (assert-equal #:expect "alice" #:got (car pair)
          #:name "the user name")
        (assert-equal #:expect "s3cret" #:got (cdr pair)
          #:name "the secret"))
      (assert-matches #:pattern (make-regexp "no username and password form")
        #:got (password-refusal-message
               (lambda () (parse-form-extraction "{\"error\":\"no-login-form\"}")))
        #:name "a missing form is one sentence")
      (assert-matches #:pattern (make-regexp "one non-empty line")
        #:got (password-refusal-message
               (lambda () (parse-form-extraction
                           "{\"username\":\"\",\"password\":\"s\"}")))
        #:name "an empty field is refused before the backend")
      (assert-matches #:pattern (make-regexp "not a JSON object")
        #:got (password-refusal-message
               (lambda () (parse-form-extraction "not json")))
        #:name "a page's non-JSON answer is a refusal"))))

(define (spec)
  (veritas-run password-suite))
