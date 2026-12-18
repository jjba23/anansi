;; anansi -- the browser's page tree as a file, spec for `(anansi page-tree)`
;; and the session's export command (README.md, the roadmap, task M7-03)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M7-03 asks for a page tree export beside the engine's own accessibility tree.
;; The session's half is `session-page-tree' (a datum: tabs, children, panes and
;; buffers); this suite proves the file's half: an envelope with a version and a
;; digest over the written text, an atomic write in mode 0600, the XDG default,
;; and a refusal with a sentence for a datum that is not a page tree.

(define-module (veritas unit page-tree)
  #:use-module (veritas veritas)
  #:use-module (anansi page-tree)
  #:use-module (anansi session)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

(define (call-with-temporary-directory thunk)
  (let ((path (string-append (temporary-directory)
                             "/anansi-page-tree-"
                             (symbol->string (gensym "page-tree-"))
                             "-"
                             (number->string (getpid)))))
    (mkdir path)
    (define (cleanup)
      ;; The page-tree command creates `<directory>/anansi/page-tree.scm', so
      ;; cleanup removes a tree, not a handful of files.
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (let ((entry (string-append path "/" name)))
                      (when (file-exists? entry)
                        (system* "rm" "-rf" entry)))))
                (scandir path))
      (catch #t (lambda () (rmdir path)) (lambda arguments #t)))
    (catch #t
           (lambda ()
             (let ((result (thunk path)))
               (cleanup)
               result))
           (lambda (key . arguments)
             (cleanup)
             (apply throw key arguments)))))

(define (sample-tree)
  '(anansi-page-tree
    (version 1)
    (active-tab 1)
    (tabs
     (tab (id 1) (parent #f) (title "Docs") (pinned #f) (lifecycle loaded)
          (depth 0) (expanded #f)
          (panes (pane (focus #t) (scroll 0)
                       (buffer (id 1) (url "https://example.org/docs")
                               (title "Docs") (engine chromium) (load loaded)))))
     (tab (id 2) (parent 1) (title "Sub") (pinned #t) (lifecycle unloaded)
          (depth 1) (expanded #t)
          (panes (pane (focus #t) (scroll 40)
                       (buffer (id 2) (url "https://example.org/sub")
                               (title "Sub") (engine chromium) (load unloaded))))))))

(define (refusal-message thunk)
  (catch 'page-tree-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

(define page-tree-suite
  (suite "the page tree is a versioned file a screen reader can walk"
    (test "the envelope carries a version, a digest of the tree and the tree"
      (let* ((tree (sample-tree))
             (datum (page-tree-datum tree))
             (clauses (cdr datum)))
        (assert-eq #:expect 'anansi-page-tree-file
          #:got (car datum)
          #:name "the envelope names itself")
        (assert-equal #:expect (list 'version (page-tree-version))
          #:got (assq 'version clauses)
          #:name "the envelope carries the version this module writes")
        (assert-true (string-prefix? "sha256:" (cadr (assq 'digest clauses)))
          #:name "the digest is a sha256 over the written tree")
        (assert-equal #:expect (list 'tree tree)
          #:got (assq 'tree clauses)
          #:name "the envelope holds the tree datum itself")))

    (test "the digest covers the text, so the file reads back as what was written"
      (let* ((tree (sample-tree))
             (text (page-tree-text tree))
             (datum (with-input-from-string text read))
             ;; The envelope's clause is `(tree DATUM)', so the datum is its cadr.
             (read-back (cadr (assq 'tree (cdr datum)))))
        (assert-true (string-prefix? ";; anansi page tree -- version 1" text)
          #:name "the file opens with a header naming its version")
        (assert-equal #:expect text
          #:got (page-tree-text read-back)
          #:name "the text reads back as the same datum and writes the same text")))

    (test "a written page tree is mode 0600 and holds the tree whole"
      (call-with-temporary-directory
       (lambda (directory)
         (let ((path (string-append directory "/page-tree.scm")))
           (write-page-tree! path (sample-tree))
           (assert-equal #:expect #o600
             #:got (logand (stat:mode (stat path)) #o777)
             #:name "the page tree is readable only by its owner")
           (let* ((text (call-with-input-file path get-string-all))
                  (datum (with-input-from-string text read))
                  (clauses (cdr datum)))
             (assert-equal #:expect (page-tree-text (sample-tree))
               #:got text
               #:name "the file is the text the module writes")
             (assert-equal #:expect (list 'tree (sample-tree))
               #:got (assq 'tree clauses)
               #:name "the tree comes back whole"))))))

    (test "a datum that is not a page tree and a path that is not a string are refused"
      (call-with-temporary-directory
       (lambda (directory)
         (let ((path (string-append directory "/never.scm")))
           (assert-true (string? (refusal-message
                                  (lambda () (write-page-tree! path '(not-a-tree)))))
             #:name "a tree datum starts with anansi-page-tree")
           (assert-false (file-exists? path)
             #:name "and nothing was written")
           (assert-true (string? (refusal-message
                                  (lambda () (page-tree-text '(anansi-session (version 1))))))
             #:name "another module's datum is not a page tree")
           (assert-true (string? (refusal-message
                                  (lambda () (write-page-tree! 42 (sample-tree)))))
             #:name "a page tree file name is a string")))))

    (test "the default file lives under the XDG state directory"
      (let ((state (getenv "XDG_STATE_HOME"))
            (home (getenv "HOME")))
        (dynamic-wind
          (lambda () #t)
          (lambda ()
            (setenv "XDG_STATE_HOME" "/tmp/xdg-state")
            (setenv "HOME" "/tmp/home")
            (assert-equal #:expect "/tmp/xdg-state/anansi/page-tree.scm"
              #:got (default-page-tree-file)
              #:name "XDG_STATE_HOME names the state directory first")
            (unsetenv "XDG_STATE_HOME")
            (assert-equal #:expect "/tmp/home/.local/state/anansi/page-tree.scm"
              #:got (default-page-tree-file)
              #:name "home is the fallback when no state directory is named"))
          (lambda ()
            (if state (setenv "XDG_STATE_HOME" state) (unsetenv "XDG_STATE_HOME"))
            (if home (setenv "HOME" home) (unsetenv "HOME"))))))

    (test "the session's page tree is a datum of tabs, children, panes and buffers"
      (let* ((recorded (vector '()))
             (session (make-session
                       #:request (lambda (method parameters)
                                   (vector-set! recorded 0
                                                (cons (cons method parameters)
                                                      (vector-ref recorded 0)))
                                   (if (equal? method "view.create")
                                     (list (cons "view" "v1"))
                                     '()))
                       #:close (lambda () #t)
                       #:send (lambda (message) (eq? message message)))))
        (session-dispatch session 'open-url (list "https://one.example/"))
        (session-dispatch session 'tab-new (list "https://two.example/"))
        (let* ((tree (session-page-tree session))
               (clauses (cdr tree))
               (tabs (cdr (assq 'tabs clauses)))
               (first-tab (cdr (car tabs)))
               (second-tab (cdr (cadr tabs))))
          (assert-eq #:expect 'anansi-page-tree
            #:got (car tree)
            #:name "the datum names itself")
          (assert-equal #:expect (list 'version 1)
            #:got (assq 'version clauses)
            #:name "the page tree has its own version")
          (assert-equal #:expect 2
            #:got (length tabs)
            #:name "one node per tab in the strip")
          (assert-equal #:expect 1
            #:got (cadr (assq 'id first-tab))
            #:name "the first tab keeps its id")
          (assert-equal #:expect 1
            #:got (cadr (assq 'parent second-tab))
            #:name "the second tab names the tab it hangs under")
          (assert-true (eq? #t (cadr (assq 'expanded second-tab)))
            #:name "a tab with a parent in the strip is expanded")
          (assert-true (pair? (assq 'panes first-tab))
            #:name "every tab's frame is written as its panes")
          (let* ((panes (cdr (assq 'panes first-tab)))
                 (pane (cdr (car panes))))
            (assert-true (pair? (assq 'buffer pane))
              #:name "and a pane names the buffer it shows")))))

    (test "the page-tree command writes the file, says where, and counts the tabs"
      (call-with-temporary-directory
       (lambda (directory)
         ;; No `dynamic-wind' here: a `session-dispatch' may unwind through a
         ;; prompt, which would run the after-thunk and restore the environment
         ;; in the middle of the test.  The variable is put back at the end.
         (let ((state (getenv "XDG_STATE_HOME"))
               (result #f))
           (setenv "XDG_STATE_HOME" directory)
           (let* ((recorded (vector '()))
                  (session (make-session
                            #:request (lambda (method parameters)
                                        (vector-set! recorded 0
                                                     (cons (cons method parameters)
                                                           (vector-ref recorded 0)))
                                        (if (equal? method "view.create")
                                          (list (cons "view" "v1"))
                                          '()))
                            #:close (lambda () #t)
                            #:send (lambda (message) (eq? message message)))))
             (session-dispatch session 'open-url (list "https://one.example/"))
             (session-dispatch session 'tab-new (list "https://two.example/"))
             (let ((path (session-dispatch session 'page-tree '()))
                   (echo (session-echo session)))
               (assert-equal #:expect (string-append directory "/anansi/page-tree.scm")
                 #:got path
                 #:name "the command returns the file it wrote")
               (assert-true (file-exists? path)
                 #:name "and the file is really there")
               (assert-equal #:expect (page-tree-text (session-page-tree session))
                 #:got (call-with-input-file path get-string-all)
                 #:name "the file is the session's page tree")
               (assert-true (and (any (lambda (row)
                                        (string-contains row "2 tabs"))
                                      echo)
                              #t)
                 #:name "the echo area says how many tabs were written")
               (set! result path)))
           (if state
             (setenv "XDG_STATE_HOME" state)
             (unsetenv "XDG_STATE_HOME"))
           result))))))

(define (spec)
  (veritas-run page-tree-suite))
