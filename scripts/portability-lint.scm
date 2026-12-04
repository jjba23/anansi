;; navigisto -- the portability lint
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Structural portability, as a thing the gate can fail.
;;
;; README.org invariant 12 says portability is structural: an OS conditional
;; lives in `platform/`, `view/` or an engine adapter, and nowhere else.  A rule
;; nobody can check is a rule that holds until the first hurried commit, so this
;; program is what `maak lint` runs: it walks the checkout, reads every Rust and
;; Scheme source file, and reports a conditional-compilation test that selects an
;; OS in a place that has no business selecting one.
;;
;;   guile scripts/portability-lint.scm [ROOT]
;;
;; ROOT defaults to the current directory.  The exit status is 0 when the tree is
;; portable and 1 when a conditional was found, so a task runner needs to read
;; nothing but the status; the findings go to standard error, one per line, in
;; the `file:line: text` shape a compiler uses, so an editor can jump to them.
;;
;; What counts as an OS conditional:
;;
;;   #[cfg(target_os = "linux")]     cfg!(windows)     #[cfg(unix)]
;;   #[cfg(all(target_family = "unix", ...))]
;;   (cond-expand (linux ...) (else ...))   <- in Scheme
;;
;; What does not: a comment.  Every file in this tree talks *about* the rule, and
;; a lint that failed on the sentence describing it would be a lint people turn
;; off.  Comment-only lines and trailing comments are stripped before matching,
;; which is why the five doc comments that say `cfg(target_os)` are not findings:
;; they are prose, and the lint reads code.
;;
;; Where a conditional is allowed -- the crates whose whole job is to be one
;; platform's answer -- is listed once, below, and named rather than matched by a
;; rule of thumb: `platform-*` is the OS services, `view-*` is the display
;; backends, `engine-*` is the engine adapters, and the helper directories are
;; the engine seams the README's layout already names.

(use-modules (ice-9 ftw)
             (ice-9 rdelim)
             (ice-9 regex)
             (srfi srfi-1)
             (srfi srfi-13))

;; Directories that are not source at all: build output, the compiler's cache,
;; the test runner's reports, and the Git database.
(define %skipped-directories
  '(".git" ".cache" "target" "reports" "dist" "result" "node_modules"))

;; Files the walk reads.  Rust and Scheme, the two languages the tree is written
;; in; a C or C++ shim would be named here when one exists.
(define %source-suffixes
  '(".rs" ".scm"))

;; Where an OS conditional is allowed, as path prefixes relative to the root.
;; Spelled out rather than inferred, because the point of the lint is that the
;; answer is a short list a reviewer can check -- and spelled out *per engine*
;; rather than as `engine-`, because `engine-mock` is a test double and a prefix
;; that whitelisted it would whitelist the one crate whose portability nobody
;; needs.
(define %allowed-prefixes
  '("host/crates/platform-"
    "host/crates/view-"
    "host/crates/engine-chromium-cef/"
    "host/crates/engine-webview2/"
    "host/crates/engine-webkit/"
    "host/crates/engine-servo/"
    "host/cef/"
    "cef/"
    "webkit-helper/"
    "servo-helper/"))

;; The Rust conditions that select an operating system rather than a feature.
;; `target_os`, `target_family`, `target_arch`, `target_env`, `target_vendor`
;; and `target_pointer_width` are the cfg keys; `windows` and `unix` are the
;; shorthand predicates a cfg may name directly, including inside `not(...)`.
;; Written with POSIX character classes and no `\s`, because this regexp engine
;; is POSIX-extended: a `\s` here would be the letter `s`, and the lint would
;; quietly stop matching half of what it is for.
(define %rust-condition
  (make-regexp
   (string-append "cfg!?[[:space:]]*\\(.*("
                  "target_os|target_family|target_arch|target_env"
                  "|target_vendor|target_pointer_width"
                  "|[^_[:alnum:]](windows|unix)[^_[:alnum:]])")))

;; The Scheme spelling of the same question: a `cond-expand` that names an OS.
;;
;; Line-level on purpose: a `cond-expand` that never names an OS is a feature
;; test and is fine anywhere, and a clause list so long that its OS clause lands
;; on the next line is a shape a reviewer would ask to rewrite anyway.
(define %scheme-condition
  (make-regexp
   "cond-expand.*(linux|gnu-linux|darwin|macos|windows|mingw|unix|bsd|android)"))

;; A comment starts at `//` or at a `;` in Scheme.  `//` inside a URL
;; ("https://...") is not a comment, which is the one exception the strip makes.
(define (strip-comment line rust?)
  "Return LINE with its comment removed.

Comment-only lines become empty strings, and a trailing comment is cut at the
marker, so the lint reads code and not the prose around it.  A `//` immediately
after a colon is left alone, because that is a URL in a string literal and not
the start of a comment."
  (if rust?
    (let loop ((index 0))
      (let ((found (string-contains line "//" index)))
        (cond
          [(not found) line]
          [(and (> found 0) (char=? (string-ref line (1- found)) #\:))
           (loop (+ found 2))]
          [else (substring line 0 found)])))
    (let ((found (string-index line #\;)))
      (if found (substring line 0 found) line))))

;; A string literal is data, not a condition: this program's own pattern table
;; names every keyword it looks for, and a lint that failed on its own source
;; would be a lint nobody could keep switched on.  Removing the literal also gets
;; the case that matters in the other direction right -- `#[cfg(target_os =
;; "linux")]` keeps its `target_os` after the string is gone, so the finding
;; stays and only the noise goes.
(define (strip-strings line)
  "Return LINE with the body of every string literal removed."
  (let loop ((index 0) (out '()) (quoted? #f))
    (if (>= index (string-length line))
      (list->string (reverse out))
      (let ((character (string-ref line index)))
        (cond
          [quoted?
            (cond
              [(char=? character #\\)
               (loop (+ index 2) out #t)]
              [(char=? character #\")
               (loop (+ index 1) (cons character out) #f)]
              [else (loop (+ index 1) out #t)])]
          [(char=? character #\")
           (loop (+ index 1) (cons character out) #t)]
          [else (loop (+ index 1) (cons character out) #f)])))))

(define (rust-file? path)
  (string-suffix? ".rs" path))

(define (source-file? path)
  (any (lambda (suffix) (string-suffix? suffix path)) %source-suffixes))

(define (skipped-directory? name)
  (or (member name %skipped-directories)
    (string-prefix? "." name)
    ;; `result` and `result-<name>` are Guix build symlinks, not source.
    (string-prefix? "result" name)))

(define (allowed-path? relative)
  "Return #t when an OS conditional is allowed in RELATIVE."
  (any (lambda (prefix) (string-prefix? prefix relative)) %allowed-prefixes))

;; A fresh file tree containing only the source files the lint reads, found by a
;; walk that never opens a directory it has no business in: `target/` holds
;; hundreds of thousands of files and the lint must not spend a second in it.
(define (source-tree root)
  (define (children-of path)
    (map (lambda (name) (string-append path "/" name))
         (or (scandir path (lambda (name) (not (skipped-directory? name)))) '())))
  (let loop ((stack (list root)) (found '()))
    (if (null? stack)
      (reverse found)
      (let* ((path (car stack))
             (stat (false-if-exception (lstat path))))
        (cond
          [(not stat) (loop (cdr stack) found)]
          [(eq? 'directory (stat:type stat))
           (loop (append (children-of path) (cdr stack)) found)]
          [(and (eq? 'regular (stat:type stat)) (source-file? path))
           (loop (cdr stack) (cons path found))]
          [else (loop (cdr stack) found)])))))

(define (relative-to root path)
  (let ((prefix (if (string-suffix? "/" root) root (string-append root "/"))))
    (if (string-prefix? prefix path) (substring path (string-length prefix)) path)))

(define (finding-at path number line)
  "Return one finding: where a conditional is, and the line it is on."
  (list path number (string-trim-both line)))

(define (findings-in-file path relative)
  "Return the findings of one file, as (PATH LINE-NUMBER TEXT) triples."
  (let ((rust? (rust-file? path)))
    (call-with-input-file path
                          (lambda (port)
                            (let loop ((line (read-line port)) (number 0) (found '()))
                              (cond
                                [(eof-object? line) (reverse found)]
                                [else
                                  (let* ((number (+ number 1))
                                         (code (strip-strings (strip-comment line rust?)))
                                         (pattern (if rust? %rust-condition %scheme-condition))
                                         (matches (and (not (string-null? (string-trim code)))
                                                    (regexp-exec pattern code))))
                                    (loop (read-line port)
                                          number
                                          (if matches
                                            (cons (finding-at path number line) found)
                                            found)))]))))))

(define (report findings)
  (for-each
   (lambda (finding)
     (format (current-error-port) "~a:~a: ~a~%"
             (first finding) (second finding) (third finding)))
   findings))

;; Where a conditional is allowed, as one phrase a failure can quote.
(define (allowed-text)
  "Return the allowed locations as a phrase a message can carry."
  (string-join %allowed-prefixes ", "))

(define (main arguments)
  (let* ((root (if (null? (cdr arguments)) "." (cadr arguments)))
         (files (source-tree root))
         (findings
          (append-map (lambda (path)
                        (let ((relative (relative-to root path)))
                          (if (allowed-path? relative)
                            '()
                            (findings-in-file path relative))))
                      (sort files string<?))))
    (cond
      [(null? findings)
       (format #t "the portability lint read ~a source files and found nothing outside ~a~%"
               (length files)
               (allowed-text))
       0]
      [else
        (report findings)
        (format (current-error-port)
                "~%~a OS conditional(s) outside ~a (README.org, invariant 12)~%"
                (length findings)
                (allowed-text))
        1])))

;; A script, not a module: run it, and let its exit status be the lint's answer.
(exit (main (command-line)))
