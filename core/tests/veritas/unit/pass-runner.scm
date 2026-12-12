;; anansi -- the pass process runner, spec for `(anansi core)'s pass-runner
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The adapter builds subcommand arguments; this runner adds the `pass`
;; executable once and gives a write its standard input.  A temporary shell
;; script stands in for `pass`, so the test proves the argv the process actually
;; receives, not a Scheme closure that agrees with itself.  The secret must be on
;; stdin and never in the argument list.

(define-module (veritas unit pass-runner)
  #:use-module (veritas veritas)
  #:use-module (anansi core)
  #:use-module (ice-9 textual-ports)
  #:export (spec))

(define %runner
  (module-ref (resolve-module '(anansi core)) 'pass-runner))

(define %keepassxc-runner
  (module-ref (resolve-module '(anansi core)) 'keepassxc-runner))

(define (temp-dir)
  (or (getenv "TMPDIR") "/tmp"))

(define (now-token)
  (let ((now (gettimeofday)))
    (format #f "~a-~a" (car now) (cdr now))))

(define (restore-environment name old)
  (if old (setenv name old) (unsetenv name)))

(define (write-answer path text)
  (call-with-output-file path (lambda (port) (display text port))))

(define (read-answer path)
  (call-with-input-file path get-string-all))

(define (write-script path)
  (write-answer
   path
   (string-append
    "#!/bin/sh\n"
    "printf '%s\\n' \"$@\" >> \"$ANANSI_PASS_ARGV\"\n"
    "if [ \"$1\" = \"ls\" ]; then printf 'web/https/example.com\\n'; fi\n"
    "if [ \"$1\" = \"insert\" ]; then cat >> \"$ANANSI_PASS_STDIN\"; fi\n"
    "if [ \"$1\" = \"add\" ]; then cat >> \"$ANANSI_PASS_STDIN\"; fi\n")))

(define runner-suite
  (suite
    "the pass process runner (M5-03)"
    (test "read runs pass once with the subcommand arguments and returns its output"
      (let* ((token (now-token))
             (script (format #f "~a/anansi-pass-~a.sh" (temp-dir) token))
             (argv (format #f "~a/anansi-pass-~a-argv" (temp-dir) token))
             (stdin (format #f "~a/anansi-pass-~a-stdin" (temp-dir) token))
             (old-argv (getenv "ANANSI_PASS_ARGV"))
             (old-stdin (getenv "ANANSI_PASS_STDIN")))
        (write-script script)
        (chmod script #o755)
        (setenv "ANANSI_PASS_ARGV" argv)
        (setenv "ANANSI_PASS_STDIN" stdin)
        (dynamic-wind
          (lambda () #t)
          (lambda ()
            (let ((answer (%runner 'read (list "ls" "web/https/example.com") #f script)))
              (assert-equal #:expect 0 #:got (car answer)
                #:name "the process ended with status 0")
              (assert-equal #:expect "web/https/example.com\n" #:got (cdr answer)
                #:name "the output is the command's standard output")
              (assert-equal #:expect "ls\nweb/https/example.com\n"
                #:got (read-answer argv)
                #:name "the executable received the subcommand exactly once")))
          (lambda ()
            (restore-environment "ANANSI_PASS_ARGV" old-argv)
            (restore-environment "ANANSI_PASS_STDIN" old-stdin)
            (when (file-exists? script) (delete-file script))
            (when (file-exists? argv) (delete-file argv))
            (when (file-exists? stdin) (delete-file stdin))))))

    (test "write sends the secret on stdin, not in the argument list"
      (let* ((token (now-token))
             (script (format #f "~a/anansi-pass-~a-w.sh" (temp-dir) token))
             (argv (format #f "~a/anansi-pass-~a-w-argv" (temp-dir) token))
             (stdin (format #f "~a/anansi-pass-~a-w-stdin" (temp-dir) token))
             (old-argv (getenv "ANANSI_PASS_ARGV"))
             (old-stdin (getenv "ANANSI_PASS_STDIN")))
        (write-script script)
        (chmod script #o755)
        (setenv "ANANSI_PASS_ARGV" argv)
        (setenv "ANANSI_PASS_STDIN" stdin)
        (dynamic-wind
          (lambda () #t)
          (lambda ()
            (let ((answer (%runner 'write
                                   (list "insert" "-m" "-f"
                                         "web/https/example.com/alice")
                                   "s3cret\n"
                                   script)))
              (assert-equal #:expect 0 #:got (car answer)
                #:name "the write ended with status 0")
              (assert-equal #:expect "insert\n-m\n-f\nweb/https/example.com/alice\n"
                #:got (read-answer argv)
                #:name "only the entry path is an argument")
              (assert-false (string-contains (read-answer argv) "s3cret")
                #:name "the secret is absent from the argument list")
              (assert-equal #:expect "s3cret\n" #:got (read-answer stdin)
                #:name "and reaches the process on standard input")))
          (lambda ()
            (restore-environment "ANANSI_PASS_ARGV" old-argv)
            (restore-environment "ANANSI_PASS_STDIN" old-stdin)
            (when (file-exists? script) (delete-file script))
            (when (file-exists? argv) (delete-file argv))
            (when (file-exists? stdin) (delete-file stdin))))))

    (test "the KeePassXC runner sends both passwords on stdin, not in the argument list"
      (let* ((token (now-token))
             (script (format #f "~a/anansi-keepassxc-~a.sh" (temp-dir) token))
             (argv (format #f "~a/anansi-keepassxc-~a-argv" (temp-dir) token))
             (stdin (format #f "~a/anansi-keepassxc-~a-stdin" (temp-dir) token))
             (old-argv (getenv "ANANSI_PASS_ARGV"))
             (old-stdin (getenv "ANANSI_PASS_STDIN")))
        (write-script script)
        (chmod script #o755)
        (setenv "ANANSI_PASS_ARGV" argv)
        (setenv "ANANSI_PASS_STDIN" stdin)
        (dynamic-wind
          (lambda () #t)
          (lambda ()
            (let ((answer (%keepassxc-runner
                           'write
                           (list "add" "-q" "-u" "alice" "--url" "https://example.com"
                                 "-p" "/tmp/passwords.kdbx"
                                 "web/https/example.com/alice")
                           "master\ns3cret\n"
                           script)))
              (assert-equal #:expect 0 #:got (car answer)
                #:name "the write ended with status 0")
              (assert-equal #:expect (string-append
                                      "add\n-q\n-u\nalice\n--url\nhttps://example.com\n"
                                      "-p\n/tmp/passwords.kdbx\n"
                                      "web/https/example.com/alice\n")
                #:got (read-answer argv)
                #:name "the executable received the subcommand exactly once")
              (assert-false (string-contains (read-answer argv) "master")
                #:name "the database password is absent from the argument list")
              (assert-false (string-contains (read-answer argv) "s3cret")
                #:name "the entry secret is absent from the argument list")
              (assert-equal #:expect "master\ns3cret\n" #:got (read-answer stdin)
                #:name "both passwords reach the process on standard input")))
          (lambda ()
            (restore-environment "ANANSI_PASS_ARGV" old-argv)
            (restore-environment "ANANSI_PASS_STDIN" old-stdin)
            (when (file-exists? script) (delete-file script))
            (when (file-exists? argv) (delete-file argv))
            (when (file-exists? stdin) (delete-file stdin))))))))

(define (spec)
  (veritas-run runner-suite))
