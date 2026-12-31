;; anansi -- the docs consistency gate
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The documents and the tree, as a thing the gate can fail (issue #46).
;;
;; `scripts/docs-gate.scm' reads the live core: it asks whether every command is
;; documented and reachable and whether every public export says what it does.
;; This program reads the other half -- the documents against the tree they
;; describe -- because the v1.1.1 documentation pass found real drift that no
;; step failed on:
;;
;;   * a Markdown `[text](path)' or `![alt](path)' link whose target does not
;;     exist -- every document in the tree is Markdown now;
;;   * an `ADR-NNN' reference to a number with no record in `docs/adr/', or a
;;     number that is not one of the gaps `docs/adr/README.md' documents;
;;   * a tree path, a `maak <task>' or an `ANANSI_*' variable a document names
;;     that the tree does not have;
;;   * a `--flag' a document names that no anansi binary accepts (another
;;     program's flags are allow-listed by name), and a top-level entry the
;;     repository layout omits;
;;   * the manual's settings table disagreeing with `config/key-specs.scm' (a
;;     wrong default, a missing row or an extra row), or its key tables
;;     disagreeing with the bindings in `core/anansi/keys.scm';
;;   * a capability-matrix row whose answer differs from the adapter's own
;;     audit (`capabilities.rs'), or a row missing from the matrix;
;;   * an ADR without the standard heading and Status/Date/Milestone header, or
;;     one that is missing from `docs/adr/README.md's table.
;;
;;   guile -L core -L . scripts/docs-consistency.scm [--root DIR]
;;
;; DIR defaults to the repository root.  The gate reads only files (no network,
;; no browser, no display) and imports the live `(config key-specs)' and
;; `(anansi keys)' modules, so the manual is compared with the inventory and the
;; keymaps that ship, not with a second copy of them.  `docs/release-notes.md'
;; is a historical record whose old references stay quoted; it is not scanned
;; for current-tree claims.
;;
;; Exit status: 0 when there are no findings, 1 when there are, 2 for an
;; unusable command line.

(use-modules (anansi keys)
             (config key-specs)
             (ice-9 format)
             (ice-9 ftw)
             (ice-9 regex)
             (ice-9 textual-ports)
             (srfi srfi-1)
             (srfi srfi-13))

;; The directory the documents and the tree are read from.
(define %root (make-parameter "."))

(define (root-path relative)
  "Return RELATIVE under the root being checked."
  (string-append (%root) "/" relative))

(define (read-text relative)
  "Return the text of RELATIVE under the root, or #f when it is not there."
  (let ((path (root-path relative)))
    (and (file-exists? path)
      (call-with-input-file path
                            (lambda (port)
                              (set-port-encoding! port "UTF-8")
                              (get-string-all port))))))

(define (finding file template . arguments)
  "Return one finding: FILE and the sentence TEMPLATE formats."
  (string-append file ": " (apply format #f template arguments)))

;; ====== The documents ======

;; README.md, the chapters under docs/ (release notes are history, not a
;; current-tree claim), and every ADR record.
(define (document-files)
  (append
   (list "README.md")
   (map (lambda (name) (string-append "docs/" name))
        (sort (filter (lambda (name)
                        (and (string-suffix? ".md" name)
                          (not (string=? name "release-notes.md"))))
                      (or (scandir (root-path "docs")) '()))
              string<?))
   (map (lambda (name) (string-append "docs/adr/" name))
        (sort (filter (lambda (name) (string-suffix? ".md" name))
                      (or (scandir (root-path "docs/adr")) '()))
              string<?))))

;; The documents as `(PATH . TEXT)' pairs, in a stable order.
(define (document-texts)
  (filter-map (lambda (path)
                (let ((text (read-text path)))
                  (and text (cons path text))))
              (document-files)))

;; Every match of RX in TEXT as match objects, left to right.
(define (all-matches rx text)
  (let loop ((start 0) (found '()))
    (let ((match (regexp-exec rx text start)))
      (if match
        (let ((end (match:end match 0)))
          (loop (if (= end start) (+ end 1) end) (cons match found)))
        (reverse found)))))

(define (strip-code cell)
  "Return CELL without one surrounding emphasis pair -- `=x=' or `` `x' `` -- trimmed."
  (let ((trimmed (string-trim-both cell)))
    (if (and (>= (string-length trimmed) 2)
          (memv (string-ref trimmed 0) '(#\= #\`))
          (char=? (string-ref trimmed 0)
                  (string-ref trimmed (- (string-length trimmed) 1))))
      (string-trim-both (substring trimmed 1 (- (string-length trimmed) 1)))
      trimmed)))

;; ====== Links ======

;; The text of TEXT with its fenced code blocks and inline code spans removed:
;; a document that explains Markdown -- `[text](path)', `![alt](path)' -- is
;; writing about links, not linking, and a link reader must not read its
;; examples as claims about the tree.
(define (prose-text text)
  (let loop ((lines (string-split text #\newline))
             (in-fence? #f)
             (kept '()))
    (if (null? lines)
      (string-join (reverse kept) "\n")
      (let ((line (car lines)))
        (cond
          [(string-prefix? "```" (string-trim line))
           (loop (cdr lines) (not in-fence?) kept)]
          [in-fence? (loop (cdr lines) in-fence? kept)]
          [else
            (loop (cdr lines) in-fence?
                  (cons (drop-code-spans line) kept))])))))

;; One line without its inline code spans: `x' and ``x'' alike.
(define (drop-code-spans line)
  (let loop ((index 0) (out '()))
    (if (>= index (string-length line))
      (apply string-append (reverse out))
      (let ((character (string-ref line index)))
        (if (char=? character #\`)
          (let* ((ticks (let count ((at index))
                          (if (and (< at (string-length line))
                                (char=? (string-ref line at) #\`))
                            (count (+ at 1))
                            (- at index))))
                 (close (let find ((at (+ index ticks)))
                          (cond
                            [(>= at (string-length line)) #f]
                            [(and (char=? (string-ref line at) #\`)
                               (string-prefix? (make-string ticks #\`)
                                               (substring line at)))
                             at]
                            [else (find (+ at 1))]))))
            (if close
              (loop (+ close ticks) out)
              (loop (+ index 1) (cons (string character) out))))
          (loop (+ index 1) (cons (string character) out)))))))

;; Links are Markdown `[text](target)' or `![alt](target)'; an external URL, a
;; bare anchor and a `mailto:' are somebody else's to keep.  The target's
;; `#anchor' and `?query' are dropped and a trailing `"title"' is not part of
;; the path.
(define (markdown-link-targets text)
  "Return the target of every Markdown link in TEXT, in order."
  (let ((prose (prose-text text)))
    (let loop ((offset 0) (targets '()))
      (let* ((close (string-contains prose "](" offset))
             (start (and close (+ close 2)))
             (end (and start (string-index prose #\) start))))
        (if (or (not close) (not end))
          (reverse targets)
          (loop (+ end 1) (cons (substring prose start end) targets)))))))

;; The local path a Markdown link TARGET names, or #f for a link that is not a
;; repository file.
(define (markdown-local-path target)
  (let* ((trimmed (string-trim-both target))
         (bare (car (string-split trimmed #\space)))
         (anchor (string-index bare #\#))
         (query (string-index bare #\?))
         (end (cond
                [(and anchor query) (min anchor query)]
                [anchor anchor]
                [query query]
                [else (string-length bare)]))
         (local (substring bare 0 end)))
    (and (not (string-null? local))
      (not (string-prefix? "/" local))
      (not (string-prefix? "~" local))
      (not (string-contains local "://"))
      (not (string-prefix? "mailto:" local))
      local)))

(define (link-findings documents)
  (append-map
   (lambda (document)
     (let ((path (car document))
           (text (cdr document)))
       (let ((directory (dirname path)))
         (filter-map
          (lambda (target)
            (let ((local (markdown-local-path target)))
              (and local
                (let ((resolved (if (string=? directory ".")
                                  local
                                  (string-append directory "/" local))))
                  (and (not (file-exists? (root-path resolved)))
                    (finding path "link (~a) points at ~a, which is not in the tree"
                             target resolved))))))
          (markdown-link-targets text)))))
   documents))

;; ====== ADR numbers ======

;; The gaps docs/adr/README.md documents: numbers cited by the records and
;; chapters that followed them, or skipped while M9's measurements were
;; recorded, and never written.  Kept explicit here so a dangling reference to
;; an undocumented gap is still a finding.
(define (number-range first last)
  (map (lambda (n)
         (cond
           [(< n 10) (string-append "00" (number->string n))]
           [(< n 100) (string-append "0" (number->string n))]
           [else (number->string n)]))
       (iota (+ 1 (- last first)) first)))

(define %adr-gaps
  (append (number-range 1 33)
          (number-range 35 40)
          (list "073" "074" "077")))

(define (adr-record-files)
  (let ((rx (make-regexp "^[0-9][0-9][0-9]-.*\\.md$")))
    (sort (filter (lambda (name) (regexp-exec rx name))
                  (or (scandir (root-path "docs/adr")) '()))
          string<?)))

(define (adr-record-numbers)
  (map (lambda (name) (substring name 0 3)) (adr-record-files)))

(define (adr-reference-findings documents)
  (let* ((rx (make-regexp "ADR-([0-9][0-9][0-9])"))
         (known (append (adr-record-numbers) %adr-gaps)))
    (append-map
     (lambda (document)
       (let ((path (car document))
             (text (cdr document)))
         (delete-duplicates
          (filter-map
           (lambda (match)
             (let ((number (match:substring match 1)))
               (and (not (member number known))
                 (finding path
                          (string-append
                           "ADR-~a has no record in docs/adr/ and is not one of "
                           "the documented gaps")
                          number))))
           (all-matches rx text)))))
     documents)))

;; ====== Tree paths, maak tasks and ANANSI_* variables ======

;; Directories the tasks generate and that a fresh clone does not carry.

(define %generated-prefixes '("reports/" "target/" "website/dist/"))

;; Paths a record names while saying they were never built, with the reason the
;; gate accepts them.  Keep this list short and explained.
(define %path-allow-list
  (list (cons "host/cef"
              (string-append
               "ADR-041 names the CEF shim it left unimplemented; "
               "the adapter lives in host/crates/engine-chromium-cef"))))

;; A generated directory is matched with and without its trailing slash: the
;; layout names `reports/' while a path inside it reads `reports/bench/x', and
;; the layout check asks about the bare name.
(define (generated-path? path)
  (any (lambda (prefix)
         (or (string-prefix? prefix path)
           (string=? (string-append path "/") prefix)))
       %generated-prefixes))

(define (allowed-path? path)
  (any (lambda (entry) (string-prefix? (car entry) path)) %path-allow-list))

(define (known-top-level? name)
  (and (file-exists? (root-path name)) #t))

;; The code spans in a document: `...` and =...=, one line at a time.  Scanned
;; by hand rather than with a regexp because the manual has thousands of them
;; and a regexp call per span made the gate several seconds slower.
(define (inline-code-tokens text)
  (let loop ((lines (string-split text #\newline)) (tokens '()))
    (if (null? lines)
      (reverse tokens)
      (let ((line (car lines)))
        (let line-loop ((index 0) (tokens tokens))
          (if (>= index (string-length line))
            (loop (cdr lines) tokens)
            (let ((character (string-ref line index)))
              (if (or (char=? character #\`) (char=? character #\=))
                (let ((close (string-index line character (+ index 1))))
                  (if close
                    (let ((inner (substring line (+ index 1) close)))
                      (line-loop (+ close 1)
                                 (if (string-null? inner)
                                   tokens
                                   (cons inner tokens))))
                    (line-loop (+ index 1) tokens)))
                (line-loop (+ index 1) tokens)))))))))

;; Path-like inline code tokens that start with a top-level entry of the tree.
(define (inline-path-findings documents)
  (let ((shape (make-regexp "^[A-Za-z0-9_.][A-Za-z0-9_./-]*$")))
    (define (token-finding path raw)
      (let* ((trimmed (string-trim-both raw))
             (base (cond
                     [(string-prefix? "./" trimmed) (substring trimmed 2)]
                     [(string-prefix? "../" trimmed) trimmed]
                     [else trimmed]))
             (token (if (string-suffix? "/" base)
                      (substring base 0 (- (string-length base) 1))
                      base)))
        ;; `../hygguile' and `../olive-css' name sister checkouts beside this
        ;; tree, not tree paths: a fixture outside the checkout must pass
        ;; without those siblings existing.
        (and (not (string-prefix? "../" trimmed))
          (regexp-exec shape token)
          (string-contains token "/")
          (let ((top (car (string-split token #\/))))
            (and (known-top-level? top)
              (not (generated-path? token))
              (not (allowed-path? token))
              (not (file-exists? (root-path token)))
              (finding path "path ~a is not in the tree" token))))))
    (append-map
     (lambda (document)
       (let ((path (car document))
             (text (cdr document)))
         (delete-duplicates
          (filter-map
           (lambda (raw)
             (token-finding path raw))
           (inline-code-tokens text)))))
     documents)))

;; The layout block in docs/repository.md: it is the file's one fenced block,
;; indentation is the nesting, a name ending in `/` is a directory, and every
;; file or directory it names must be in the tree (a `*` is a simple glob
;; against the directory's entries).
(define (glob->regexp pattern)
  (string-append "^"
                 (regexp-substitute/global
                  #f "\\*" pattern 'pre ".*" 'post)
                 "$"))

(define (glob-matches? directory pattern)
  (let ((rx (make-regexp (glob->regexp pattern))))
    (any (lambda (name) (and (regexp-exec rx name) #t))
         (or (scandir (root-path directory)) '()))))

(define (leading-spaces line)
  (let loop ((index 0))
    (if (and (< index (string-length line))
          (char=? (string-ref line index) #\space))
      (loop (+ index 1))
      index)))

(define (layout-entry-name token)
  "Return TOKEN without its trailing directory slash."
  (if (string-suffix? "/" token)
    (substring token 0 (- (string-length token) 1))
    token))

(define (layout-extension? token)
  (any (lambda (suffix) (string-suffix? suffix token))
       '(".org" ".md" ".scm" ".rs" ".toml" ".lock" ".nix" ".yml" ".yaml"
         ".json" ".sh" ".desktop" ".ui" ".xml" ".css" ".txt" ".jpeg" ".jpg"
         ".png" ".svg" ".c" ".h" ".py")))

(define (layout-path-token? token)
  (and (regexp-exec (make-regexp "^[A-Za-z0-9_][A-Za-z0-9_.*-]*/?$") token)
    (or (string-contains token "/")
      (string-contains token "*")
      (layout-extension? token))))

(define (layout-findings)
  (let ((text (read-text "docs/repository.md")))
    (if text
      (let loop ((lines (string-split text #\newline))
                 (in-block? #f)
                 (stack '())
                 (findings '())
                 (top-level '()))
        (if (null? lines)
          (let* ((listed (map layout-entry-name top-level))
                 (required
                  (sort
                   (filter (lambda (name)
                             (and (not (string-prefix? "." name))
                               (not (generated-path? (string-append name "/")))))
                           (or (scandir (%root)) '()))
                   string<?)))
            (append (reverse findings)
                    (filter-map
                     (lambda (name)
                       (and (not (member name listed))
                         (finding "docs/repository.md"
                                  "the layout omits top-level entry ~a, which is in the tree"
                                  name)))
                     required)))
          (let* ((line (car lines))
                 (trimmed (string-trim-both line)))
            (cond
              [(string-prefix? "```" trimmed)
               ;; A fence opens or closes: the layout block is the one fence
               ;; this file has, and the lines inside it are laid out below.
               (if in-block?
                 (loop (cdr lines) #f '() findings top-level)
                 (loop (cdr lines) #t stack findings top-level))]
              [(or (not in-block?) (string-null? trimmed))
               (loop (cdr lines) in-block? stack findings top-level)]
              [else
                (let* ((indent (leading-spaces line))
                       (gap (string-contains trimmed "  "))
                       (field (if gap (substring trimmed 0 gap) trimmed))
                       (tokens (filter (lambda (token) (not (string-null? token)))
                                       (string-split field #\space)))
                       (top-level (if (= indent 0)
                                    (append tokens top-level)
                                    top-level))
                       (paths (filter layout-path-token? tokens))
                       (stack (let pop ((rest stack))
                                (if (and (pair? rest) (>= (car (car rest)) indent))
                                  (pop (cdr rest))
                                  rest)))
                       (parent (if (null? stack) "" (cdr (car stack)))))
                  (let* ((checked
                          (filter-map
                           (lambda (token)
                             (let* ((joined (string-append parent token))
                                    (relative (if (string-suffix? "/" joined)
                                                (substring joined 0
                                                           (- (string-length joined) 1))
                                                joined)))
                               (cond
                                 [(generated-path? relative) #f]
                                 [(allowed-path? relative) #f]
                                 [(string-contains token "*")
                                  (let* ((slash (string-rindex token #\/))
                                         (directory (string-append
                                                     parent
                                                     (if slash
                                                       (substring token 0 (+ slash 1))
                                                       "")))
                                         (pattern (if slash
                                                    (substring token (+ slash 1))
                                                    token)))
                                    (and (not (glob-matches?
                                               (if (string-null? directory)
                                                 "."
                                                 directory)
                                               pattern))
                                      (finding "docs/repository.md"
                                               "the layout names ~a, which is not in the tree"
                                               relative)))]
                                 [(not (file-exists? (root-path relative)))
                                  (finding "docs/repository.md"
                                           "the layout names ~a, which is not in the tree"
                                           relative)]
                                 [else #f])))
                           paths))
                         (directories (filter (lambda (token)
                                                (string-suffix? "/" token))
                                              paths))
                         (directory (and (pair? directories) (last directories)))
                         (stack (if directory
                                  (cons (cons indent (string-append parent directory))
                                        stack)
                                  stack)))
                    (loop (cdr lines) in-block? stack
                          (append (reverse checked) findings) top-level)))]))))
      '())))

;; The tasks maak.scm exports, read from its module declaration.
(define (maak-tasks)
  (let* ((text (or (read-text "maak.scm") ""))
         (match (regexp-exec (make-regexp "#:export[ \t\n]*\\(([^)]*)\\)") text)))
    (if match
      (string-tokenize (match:substring match 1))
      '())))

;; `maak <task>' is this tree's own tooling; every task a document names must be
;; a task `maak.scm' exports.  The list is kept so a genuinely planned task could
;; be named as allowed, but it is empty today (`maak emacs' became a task in
;; v1.1.9, M13-05).
(define %task-allow-list
  '())

(define (maak-task-findings documents)
  (let ((rx (make-regexp "(^|[^A-Za-z0-9_-])maak[ \t\n]+([a-z][a-z0-9-]*)"))
        (tasks (maak-tasks))
        (allowed (map car %task-allow-list)))
    (append-map
     (lambda (document)
       (let ((path (car document))
             (text (cdr document)))
         (delete-duplicates
          (filter-map
           (lambda (match)
             (let ((task (match:substring match 2)))
               (and (not (member task tasks))
                 (not (member task allowed))
                 (finding path "maak ~a is not a task in maak.scm" task))))
           (all-matches rx text)))))
     documents)))

;; Flags of other programs that the documents quote.  A flag no anansi binary
;; accepts is either a documentation bug (v1.1.1 named `--data-dir', which no
;; option parser ever read) or belongs to another tool; the second case is named
;; here with its owner so a new flag in a document is checked.
(define %external-flag-allow-list
  '(;; Rust toolchain.
    ("--bins" . "cargo")
    ("--features" . "cargo")
    ("--lib" . "cargo")
    ("--locked" . "cargo")
    ("--no-default-features" . "cargo")
    ("--release" . "cargo")
    ("--test" . "cargo")
    ("--workspace" . "cargo")
    ;; Guix.
    ("--channels" . "guix")
    ;; pkg-config.
    ("--exists" . "pkg-config")
    ("--modversion" . "pkg-config")
    ;; KeePassXC's CLI adapter.
    ("--no-password" . "keepassxc-cli")
    ("--pw-stdin" . "keepassxc-cli")
    ;; 1Password's CLI adapter.
    ("--categories" . "op")
    ("--url" . "op")
    ("--vault" . "op")
    ;; Chromium and the CEF probe script.
    ("--no-sandbox" . "Chromium")
    ("--no-zygote-sandbox" . "Chromium")
    ("--type" . "Chromium")
    ("--force-renderer-accessibility" . "Chromium (CEF)")
    ("--remote-debugging-port" . "Chromium (CEF)")
    ("--stop-only" . "the CEF probe script")
    ;; The test and budget tools.
    ("--only-failed" . "veritas")
    ("--webkit" . "scripts/budget-gate.scm")
    ("--webkit-native" . "scripts/budget-gate.scm")
    ;; Flatpak and flatpak-builder (ADR-108): the commands the manual and the
    ;; record show, and the sandbox keys the manifest passes to `finish-args'.
    ("--command" . "flatpak")
    ("--default-branch" . "flatpak-builder")
    ("--delete-data" . "flatpak")
    ("--disable-rofiles-fuse" . "flatpak-builder")
    ("--device" . "flatpak")
    ("--filesystem" . "flatpak")
    ("--force-clean" . "flatpak-builder")
    ("--from" . "flatpak")
    ("--install" . "flatpak-builder")
    ("--repo" . "flatpak-builder")
    ("--run" . "flatpak-builder")
    ("--runtime" . "flatpak")
    ("--host" . "flatpak-spawn")
    ("--share" . "flatpak")
    ("--socket" . "flatpak")
    ("--state-dir" . "flatpak-builder")
    ("--talk-name" . "flatpak")
    ("--user" . "flatpak")
    ;; The local install script (ADR-097): `maak install' passes these, and the
    ;; manual shows them for a build that already exists.
    ("--build-dir" . "scripts/install.scm")
    ("--cef-root" . "scripts/install.scm")
    ("--destdir" . "scripts/install.scm")
    ("--guile" . "scripts/install.scm")
    ("--guild" . "scripts/install.scm")
    ("--no-cef" . "scripts/install.scm")
    ("--no-compile" . "scripts/install.scm")
    ("--prefix" . "scripts/install.scm")
    ;; The demo film (ADR-089): its own options, quoted by the manual, the record
    ;; and the repository layout where they say how to film one feature, a cut or
    ;; one format.
    ("--allow-shared-display" . "scripts/demo-gif.scm")
    ("--by-feature" . "scripts/demo-gif.scm")
    ("--config" . "scripts/demo-gif.scm")
    ("--gif-width" . "scripts/demo-gif.scm")
    ("--cut" . "scripts/demo-gif.scm")
    ("--display" . "scripts/demo-gif.scm")
    ("--feature" . "scripts/demo-gif.scm")
    ("--format" . "scripts/demo-gif.scm")
    ("--list" . "scripts/demo-gif.scm")
    ("--out" . "scripts/demo-gif.scm")
    ("--scenes" . "scripts/demo-gif.scm")
    ("--video" . "scripts/demo-gif.scm")
    ("--work" . "scripts/demo-gif.scm")))

;; The Rust sources whose quoted `--flag' strings are the CLI flags anansi
;; accepts: the host's option table and usage text, and the window process's
;; page and engine switches.
(define %cli-flag-sources
  '("host/crates/anansi-host/src/cli.rs"
    "host/crates/anansi-host/src/config_cli.rs"
    "host/crates/chrome/src/window.rs"))

(define (cli-flag-findings documents)
  (let* ((source-rx (make-regexp "\"(--[a-z][a-z0-9-]+)"))
         (doc-rx (make-regexp "(^|[^A-Za-z0-9_-])(--[a-z][a-z0-9-]+)"))
         (accepted
          (delete-duplicates
           (append-map
            (lambda (relative)
              (let* ((text (or (read-text relative) ""))
                     (test (string-contains text "#[cfg(test)]"))
                     (production (if test (substring text 0 test) text)))
                (map (lambda (match) (match:substring match 1))
                     (all-matches source-rx production))))
            %cli-flag-sources)))
         (external (map car %external-flag-allow-list)))
    (append-map
     (lambda (document)
       (let ((path (car document))
             (text (cdr document)))
         (delete-duplicates
          (filter-map
           (lambda (match)
             (let ((flag (match:substring match 2)))
               (and (not (member flag accepted))
                 (not (member flag external))
                 (finding path
                          (string-append
                           "CLI flag ~a is named in the documents but "
                           "no anansi binary accepts it")
                          flag))))
           (all-matches doc-rx text)))))
     documents)))

;; Directories and files the ANANSI_* search skips: build output, the generated
;; reports, the git database, the documents themselves and the demo media.
(define %haystack-skipped '(".git" "target" "reports" "docs" "resources"))
(define %haystack-suffixes
  '(".scm" ".rs" ".toml" ".nix" ".yml" ".yaml" ".sh" ".json" ".desktop"))

(define (haystack-file? path)
  (any (lambda (suffix) (string-suffix? suffix path)) %haystack-suffixes))

;; All source text under the root, following symlinks (a test fixture links the
;; tree it is not changing), as one string the ANANSI_* check searches.
(define (source-haystack)
  (define (children-of directory)
    (map (lambda (name) (string-append directory "/" name))
         (or (scandir directory
                      (lambda (name)
                        (and (not (member name '("." "..")))
                          (not (member name %haystack-skipped)))))
           '())))
  (let loop ((stack (list (%root))) (pieces '()))
    (if (null? stack)
      (string-join pieces "\n")
      (let* ((path (car stack))
             (info (false-if-exception (stat path))))
        (cond
          [(not info) (loop (cdr stack) pieces)]
          [(eq? 'directory (stat:type info))
           (loop (append (children-of path) (cdr stack)) pieces)]
          [(and (eq? 'regular (stat:type info)) (haystack-file? path))
           (let ((text (false-if-exception (call-with-input-file path get-string-all))))
             (loop (cdr stack) (if text (cons text pieces) pieces)))]
          [else (loop (cdr stack) pieces)])))))

(define (ansi-variable-findings documents)
  (let ((rx (make-regexp "ANANSI_[A-Z0-9_]+"))
        (haystack (source-haystack)))
    (append-map
     (lambda (document)
       (let ((path (car document))
             (text (cdr document)))
         (delete-duplicates
          (filter-map
           (lambda (match)
             (let ((variable (match:substring match 0)))
               (and (not (string-contains haystack variable))
                 (finding path "~a is named in the documents but no file in the tree reads it"
                          variable))))
           (all-matches rx text)))))
     documents)))

;; ====== The manual's settings table ======

;; A table's rule row: Org's `|----+----|' or Markdown's `| --- | --- |'.  It
;; is made of pipes, dashes, colons, plus signs and spaces, and has a dash in
;; it.  Both forms are read so the parser does not care which one a document
;; was written in.
(define (table-separator? line)
  (let ((trimmed (string-trim-both line)))
    (and (> (string-length trimmed) 0)
      (memv (string-ref trimmed 0) '(#\| #\+))
      (string-index trimmed #\-)
      (every (lambda (character)
               (memv character '(#\| #\+ #\- #\: #\space)))
             (string->list trimmed))
      #t)))

(define (table-cells line)
  (map string-trim-both (string-split line #\|)))

(define (manual-settings-rows text)
  "Return the manual's settings rows as (NAME TYPE DEFAULT) lists."
  (let loop ((lines (string-split text #\newline))
             (in-section? #f)
             (rows '()))
    (cond
      [(null? lines) (reverse rows)]
      [(and in-section? (string-prefix? "## " (car lines))) (reverse rows)]
      [(string=? (string-trim-both (car lines)) "## The settings")
       (loop (cdr lines) #t rows)]
      [in-section?
        (let ((line (car lines)))
          (if (and (string-prefix? "|" line)
                (not (table-separator? line)))
            (let ((cells (table-cells line)))
              (if (and (>= (length cells) 6)
                    (not (string=? (string-trim-both (cadr cells)) "Setting")))
                (loop (cdr lines) in-section?
                      (cons (list (strip-code (cadr cells))
                                  (string-trim-both (caddr cells))
                                  (strip-code (cadddr cells)))
                            rows))
                (loop (cdr lines) in-section? rows)))
            (loop (cdr lines) in-section? rows)))]
      [else (loop (cdr lines) in-section? rows)])))

(define (default-text spec)
  "Return the default of key-spec SPEC as the manual's table spells it."
  (let ((default (key-spec-default spec)))
    (case (key-spec-type spec)
      [(boolean) (if default "#t" "#f")]
      [(closed-set) (symbol->string default)]
      [(string) (if (string=? default "") "\"\"" default)]
      [(string-list) (if (null? default) "()" (format #f "~s" default))]
      [(duration) (if (eq? default 'off) "off" (number->string default))]
      [else (number->string default)])))

(define (settings-findings text)
  (let ((rows (manual-settings-rows text))
        (specs key-specs))
    (let* ((names (map car rows))
           (spec-names (map (lambda (spec) (symbol->string (key-spec-name spec))) specs))
           (findings '()))
      (define (add! item)
        (set! findings (cons item findings)))
      ;; Every key-spec has a row, and the manual has no row the inventory lacks.
      (for-each
       (lambda (spec)
         (let* ((name (symbol->string (key-spec-name spec)))
                (row (assoc name rows)))
           (if row
             (let ((type-cell (cadr row))
                   (default-cell (caddr row))
                   (expected (default-text spec)))
               (unless (string=? default-cell expected)
                 (add! (finding "docs/manual.md"
                                (string-append
                                 "setting ~a says its default is ~a; "
                                 "config/key-specs.scm says ~a")
                                name default-cell expected)))
               (when (eq? (key-spec-type spec) 'closed-set)
                 (for-each
                  (lambda (choice)
                    (let ((prefix (symbol->string choice)))
                      (unless (string-contains type-cell prefix)
                        (add! (finding "docs/manual.md"
                                       "setting ~a's type cell does not name the choice ~a"
                                       name prefix)))))
                  (key-spec-choices spec))))
             (add! (finding "docs/manual.md"
                            (string-append
                             "the settings table has no row for ~a, "
                             "which is in config/key-specs.scm")
                            name)))))
       specs)
      (for-each
       (lambda (name)
         (unless (member name spec-names)
           (add! (finding "docs/manual.md"
                          "the settings table names ~a, which is not in config/key-specs.scm"
                          name)))
         (when (> (count (lambda (other) (string=? other name)) names) 1)
           (add! (finding "docs/manual.md" "the settings table names ~a twice" name))))
       (delete-duplicates names))
      (reverse findings))))

;; ====== The manual's key tables ======

(define (key-tables-findings text)
  (let ((rows '())
        (line-number 0))
    ;; Collect every row: the four-column tables name emacs and cua; the
    ;; two-column tables (windows, tabs) are the emacs scheme's.
    (let loop ((lines (string-split text #\newline))
               (mode #f)
               (header? #f))
      (if (null? lines)
        '()
        (let ((line (car lines)))
          (set! line-number (+ line-number 1))
          (cond
            [(string-prefix? "| Key (emacs) |" line)
             (loop (cdr lines) 4 #t)]
            [(string-prefix? "| Key | Command |" line)
             (loop (cdr lines) 2 #t)]
            [(and mode (not (string-prefix? "|" line)))
             (loop (cdr lines) #f #f)]
            [(and mode header?)
             ;; Skip the separator row, then the data rows begin.
             (if (table-separator? line)
               (loop (cdr lines) mode #f)
               (loop (cdr lines) mode #t))]
            [(and mode (string-prefix? "|" line))
             (let ((cells (table-cells line)))
               (cond
                 [(= mode 4)
                  (when (>= (length cells) 6)
                    (set! rows
                          (cons (list line-number
                                      (list (cons "emacs" (strip-code (cadr cells)))
                                            (cons "cua" (strip-code (caddr cells))))
                                      (strip-code (cadddr cells)))
                                rows)))]
                 [else
                   (when (>= (length cells) 5)
                     (set! rows
                           (cons (list line-number
                                       (list (cons "emacs" (strip-code (cadr cells))))
                                       (strip-code (caddr cells)))
                                 rows)))]))
             (loop (cdr lines) mode #f)]
            [else (loop (cdr lines) mode header?)]))))
    (let ((bindings
           (list (cons "emacs" (keymap-bindings (key-scheme 'emacs)))
                 (cons "cua" (keymap-bindings (key-scheme 'cua))))))
      (append-map
       (lambda (row)
         (let ((number (car row))
               (by-scheme (cadr row))
               (command (caddr row)))
           (append-map
            (lambda (entry)
              (let* ((scheme (car entry))
                     (key-cell (cdr entry))
                     (table (cdr (assoc scheme bindings)))
                     (bound (assoc key-cell table))
                     (any-binding (find (lambda (pair)
                                          (eq? (cdr pair) (string->symbol command)))
                                        table)))
                (cond
                  [(string=? key-cell "—")
                   (if any-binding
                     (list (finding (format #f "docs/manual.md:~a" number)
                                    (string-append
                                     "the key table says ~a has no ~a binding, "
                                     "but ~a is bound to ~a")
                                    command scheme (car any-binding) command))
                     '())]
                  [(not bound)
                   (list (finding (format #f "docs/manual.md:~a" number)
                                  (string-append
                                   "the key table says ~a runs ~a in ~a, "
                                   "but core/anansi/keys.scm binds ~a to nothing")
                                  key-cell command scheme key-cell))]
                  [(not (eq? (cdr bound) (string->symbol command)))
                   (list (finding (format #f "docs/manual.md:~a" number)
                                  (string-append
                                   "the key table says ~a runs ~a in ~a, "
                                   "but core/anansi/keys.scm binds it to ~a")
                                  key-cell command scheme (cdr bound)))]
                  [else '()])))
            by-scheme)))
       (reverse rows)))))

;; ====== The capability matrix against the adapters' own audits ======

;; Read the `(#:export ...)` style table wording from section36.rs: each
;; `Self::Variant => "table wording"' arm inside `fn table`, giving
;; `(WORDING . VARIANT)' pairs.
(define (section36-labels)
  (let* ((text (or (read-text "host/crates/view/src/section36.rs") ""))
         (start (string-contains text "fn table"))
         (tail (if start (substring text start) ""))
         (rx (make-regexp "Self::([A-Za-z0-9_]+)[ \t\n]*=>[ \t\n]*\"([^\"]+)\"")))
    (map (lambda (match)
           (cons (match:substring match 2) (match:substring match 1)))
         (all-matches rx tail))))

;; One adapter's answers: `(VARIANT . "yes"|"negotiated"|"no")' pairs, read
;; from its capabilities.rs audit by splitting the text at each
;; `Section36::X => Answer' arm and reading the first `support: Support::...'
;; after each arm.
(define (parse-adapter-answers relative)
  (let* ((text (or (read-text relative) ""))
         (arm-rx (make-regexp "Section36::([A-Za-z0-9_]+)[ \t\n]*=>[ \t\n]*Answer"))
         (headers (all-matches arm-rx text))
         (support-rx (make-regexp "support:[ \t\n]*Support::(Yes|No|Negotiated)")))
    (let loop ((rest headers) (answers '()))
      (if (null? rest)
        (reverse answers)
        (let* ((header (car rest))
               (variant (match:substring header 1))
               (start (match:end header 0))
               (end (if (null? (cdr rest))
                      (string-length text)
                      (match:start (cadr rest) 0)))
               (chunk (substring text start end))
               (support (regexp-exec support-rx chunk)))
          (loop (cdr rest)
                (if support
                  (cons (cons variant (string-downcase (match:substring support 1)))
                        answers)
                  answers)))))))

(define (architecture-matrix-rows)
  "Return the rows of §3.6's matrix as (LABEL CHROMIUM WEBKIT SERVO) lists."
  (let* ((text (or (read-text "docs/architecture.md") ""))
         (lines (string-split text #\newline)))
    (let loop ((rest lines) (in-table? #f) (rows '()))
      (if (null? rest)
        (reverse rows)
        (let ((line (car rest)))
          (cond
            [(string-prefix? "| Capability | Chromium (CEF) | WebKit | Servo |" line)
             (loop (cdr rest) #t rows)]
            [in-table?
              (cond
                [(not (string-prefix? "|" line)) (reverse rows)]
                [(table-separator? line)
                 ;; The rule under the header row.
                 (loop (cdr rest) #t rows)]
                [else
                  (let ((cells (table-cells line)))
                    (if (>= (length cells) 6)
                      (loop (cdr rest) #t
                            (cons (list (strip-code (cadr cells))
                                        (caddr cells)
                                        (cadddr cells)
                                        (list-ref cells 4))
                                  rows))
                      (loop (cdr rest) #t rows)))])]
            [else (loop (cdr rest) #f rows)]))))))

(define (cell-answer cell)
  "The first word of a matrix cell with a trailing colon removed, lower-cased."
  (let* ((trimmed (string-trim-both cell))
         (first (if (string-null? trimmed)
                  ""
                  (car (string-tokenize trimmed))))
         (word (if (string-suffix? ":" first)
                 (substring first 0 (- (string-length first) 1))
                 first)))
    (string-downcase word)))

(define (matrix-findings)
  (let* ((audit-labels (section36-labels))
         (chromium-path "host/crates/engine-chromium-cef/src/capabilities.rs")
         (webkit-path "host/crates/engine-webkit/src/capabilities.rs")
         (servo-path "host/crates/engine-servo/src/capabilities.rs")
         (chromium (parse-adapter-answers chromium-path))
         (webkit (parse-adapter-answers webkit-path))
         (servo (parse-adapter-answers servo-path))
         (rows (architecture-matrix-rows))
         (findings '())
         (seen '()))
    (define (add! item) (set! findings (cons item findings)))
    (define (check-column label cell adapter-path adapter engine)
      (let* ((entry (find (lambda (pair) (string=? (car pair) label)) audit-labels))
             (variant (and entry (cdr entry)))
             (answer-cell (cell-answer cell))
             (expected (and variant (assoc-ref adapter variant))))
        (when variant
          (cond
            [(not expected)
             (add! (finding "docs/architecture.md"
                            (string-append
                             "the capability matrix row `~a': the ~a adapter's "
                             "audit has no answer in ~a")
                            label engine adapter-path))]
            [(not (member answer-cell '("yes" "no" "negotiated")))
             (add! (finding "docs/architecture.md"
                            (string-append
                             "the capability matrix row `~a': the ~a column begins with `~a', "
                             "not yes, negotiated or no")
                            label engine answer-cell))]
            [(not (string=? answer-cell expected))
             (add! (finding "docs/architecture.md"
                            (string-append
                             "the capability matrix row `~a': the ~a column says `~a', "
                             "but the ~a adapter answers `~a' (~a)")
                            label engine answer-cell engine expected adapter-path))]))))
    (for-each
     (lambda (row)
       (let ((label (car row)))
         (cond
           [(not (find (lambda (pair) (string=? (car pair) label)) audit-labels))
            (add! (finding "docs/architecture.md"
                           (string-append
                            "the capability matrix row `~a' is not a row in "
                            "host/crates/view/src/section36.rs")
                           label))]
           [else
             (set! seen (cons label seen))
             (check-column label (cadr row) chromium-path chromium "Chromium")
             (check-column label (caddr row) webkit-path webkit "WebKit")
             (check-column label (cadddr row) servo-path servo "Servo")])))
     rows)
    (for-each
     (lambda (pair)
       (unless (member (car pair) seen)
         (add! (finding "docs/architecture.md"
                        "the capability matrix has no row for `~a'" (car pair)))))
     audit-labels)
    (reverse findings)))

;; ====== ADR records and their index ======

(define (adr-index-names text)
  "Return the record file names `docs/adr/README.md' links."
  (let ((name-rx (make-regexp "^[0-9][0-9][0-9]-.*[.]md$")))
    (filter-map
     (lambda (target)
       (let ((name (markdown-local-path target)))
         (and name (regexp-exec name-rx name) name)))
     (markdown-link-targets text))))

(define (header-field? lines field)
  "Return #t when LINES' header names FIELD with a value."
  (let ((prefix (string-append "- " field ":")))
    (any (lambda (line)
           (let ((trimmed (string-trim-both line)))
             (and (string-prefix? prefix trimmed)
               (not (string-null?
                     (string-trim-both
                      (substring trimmed (string-length prefix))))))))
         (take (drop lines 1) (min 14 (length lines))))))

(define (adr-record-findings)
  (let* ((files (adr-record-files))
         (index (or (read-text "docs/adr/README.md") ""))
         (indexed (adr-index-names index))
         (heading-rx (make-regexp "^# ADR-([0-9][0-9][0-9]) — "))
         (findings '()))
    (define (add! item) (set! findings (cons item findings)))
    (for-each
     (lambda (name)
       (let* ((relative (string-append "docs/adr/" name))
              (text (or (read-text relative) ""))
              (lines (string-split text #\newline))
              (number (substring name 0 3))
              (heading (if (null? lines) "" (car lines)))
              (match (regexp-exec heading-rx heading)))
         (unless (and match (string=? (match:substring match 1) number))
           (add! (finding relative
                          "the heading is not the standard `# ADR-~a — ...' line"
                          number)))
         (let ((missing
                (filter-map
                 (lambda (field)
                   (and (not (header-field? lines field)) field))
                 '("Status" "Date" "Milestone"))))
           (unless (null? missing)
             (add! (finding relative
                            "the standard header is missing ~a"
                            (string-join missing ", ")))))
         (unless (member name indexed)
           (add! (finding "docs/adr/README.md"
                          "the index has no row for ~a" name)))))
     files)
    (append (reverse findings)
            (filter-map
             (lambda (name)
               (and (not (file-exists? (root-path (string-append "docs/adr/" name))))
                 (finding "docs/adr/README.md"
                          "the index names ~a, which is not in docs/adr/" name)))
             indexed))))

;; ====== Main ======

(define (usage-error message . arguments)
  (format (current-error-port) "docs-consistency: ~a~%"
          (apply format #f message arguments))
  (format (current-error-port)
          "usage: guile scripts/docs-consistency.scm [--root DIR]~%")
  2)

(define (parse-root arguments)
  (let loop ((rest arguments) (root #f))
    (cond
      [(null? rest) (cons 'ok root)]
      [(string=? (car rest) "--root")
       (if (null? (cdr rest))
         (cons 'error "the --root option needs a directory")
         (loop (cddr rest) (cadr rest)))]
      [else (cons 'error (format #f "unknown argument ~a" (car rest)))])))

(define (main arguments)
  (let* ((repository-root
          (canonicalize-path (string-append (dirname (current-filename)) "/..")))
         (parsed (parse-root (cdr arguments))))
    (if (eq? (car parsed) 'error)
      (usage-error "~a" (cdr parsed))
      (let ((root (if (cdr parsed)
                    (canonicalize-path (cdr parsed))
                    repository-root)))
        (cond
          [(not (and (file-exists? root)
                  (eq? 'directory (stat:type (stat root)))))
           (usage-error "--root ~a is not a directory" root)]
          [else
            (parameterize ((%root root))
              (let* ((documents (document-texts))
                     (findings
                      (delete-duplicates
                       (append
                        (link-findings documents)
                        (adr-reference-findings documents)
                        (inline-path-findings documents)
                        (layout-findings)
                        (maak-task-findings documents)
                        (ansi-variable-findings documents)
                        (cli-flag-findings documents)
                        (settings-findings (or (read-text "docs/manual.md") ""))
                        (key-tables-findings (or (read-text "docs/manual.md") ""))
                        (matrix-findings)
                        (adr-record-findings)))))
                (if (null? findings)
                  (begin
                    (format #t "the docs-consistency gate read ~a documents"
                            (length documents))
                    (format #t " and ~a ADR records and found nothing to report~%"
                            (length (adr-record-files)))
                    0)
                  (begin
                    (for-each (lambda (item)
                                (format (current-error-port) "~a~%" item))
                              findings)
                    (format (current-error-port)
                            "~%~a documentation finding(s) (issue #46)~%"
                            (length findings))
                    1))))])))))

;; A script, not a module: run it, and let its exit status be the gate's answer.
(exit (main (command-line)))
