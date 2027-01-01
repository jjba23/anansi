;; anansi -- the release ritual, as a task (M8-05, ADR-026)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The thing `maak release' runs.  The repository layout's tooling note says the release is
;; "version source, version copies, changelog, gate, tag, push, forge release";
;; until now that ritual was done by hand, so a patch release could forget a copy
;; or a note.  This script is the ritual, in four named steps:
;;
;;   check    the version in Cargo.toml, the core, guix.scm, default.nix, the
;;            packaging recipes, the Emacs client and the notes agree, and a tag
;;            for it either does not exist yet or points where it should;
;;   dry-run  write the artifacts twice and require them to be byte-identical,
;;            so a release that cannot be reproduced fails before a tag exists;
;;   cut      check, dry-run, and create the annotated tag and the Markdown
;;            notes from `docs/release-notes.md';
;;   publish  push the trunk and the tag and create the GitHub release with the
;;            notes `cut' wrote.
;;
;; *What the artifacts are.*  Three files plus their own manifest:
;;
;;   anansi-<version>.tar.gz       the source tree at HEAD, from `git archive'
;;                                 (which stamps every entry with the commit's
;;                                 timestamp and sorts the entries), gzipped with
;;                                 `-n' so no file name and no clock enters it;
;;   anansi-<version>.sbom.json    a CycloneDX 1.5 document: the application and
;;                                 every crate `cargo metadata --locked' names,
;;                                 with purl, licence and the Cargo.lock checksum,
;;                                 plus the two pinned siblings with their commit;
;;   anansi-<version>.notes.md     the release-notes entry rendered as Markdown;
;;   anansi-<version>.manifest.json  the three above with size and sha256.
;;
;; *Why the dry run runs twice.*  "Produces identical artifacts twice" is the
;; property a reproducible release needs, and the cheapest way to prove it is to
;; make the artifacts twice from the same commit and compare every byte.  Nothing
;; in the four files reads the clock, the user or the machine: the commit id is
;; the only identity, the gzip header carries no timestamp, the JSON is emitted
;; with a fixed key order and components sorted by name and version, and the
;; notes are a function of `docs/release-notes.md' at that commit.
;;
;; The artifacts are written under `reports/release/', which git ignores: a
;; release is a product of the tree, not a file the tree carries.
;;
;; Usage:
;;   guile scripts/release.scm check
;;   guile scripts/release.scm dry-run
;;   guile scripts/release.scm cut
;;   guile scripts/release.scm publish
;;
;; Exit status: 0 when the step succeeded, 1 when it refused with a sentence.

(use-modules (anansi file)
             (anansi sha256)
             (ice-9 format)
             (ice-9 ftw)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 regex)
             (ice-9 textual-ports)
             (json)
             (srfi srfi-1)
             (srfi srfi-11)
             (srfi srfi-13)
             (srfi srfi-14)
             ((siblings pins)
              #:select (sibling-pins pin-name pin-url pin-tag pin-commit)))

;; ====== Refusing with a sentence ======

(define (refuse message . arguments)
  (format (current-error-port) "release: ~a~%" (apply format #f message arguments))
  (exit 1))

;; ====== Where the tree is ======

(define %repo
  (canonicalize-path (string-append (dirname (current-filename)) "/..")))

(define (repo-path . parts)
  (string-join (cons %repo parts) "/"))

(define (read-text path)
  "Return PATH's whole text, or #f when there is no such file."
  (and (file-exists? path)
    (call-with-input-file path get-string-all)))

(define (write-text! path text)
  "Write TEXT to PATH, mode 0644, creating the directory it lives in."
  (write-atomic-file! path text #:mode #o644))

;; ====== Running programs ======

(define (capture program . arguments)
  "Run PROGRAM with ARGUMENTS; return the exit status and its standard output.

The standard error goes to the terminal unchanged, so a failure's own sentence
is in front of the reader and not swallowed into a string."
  (let* ((port (apply open-pipe* OPEN_READ program arguments))
         (text (get-string-all port))
         (status (close-pipe port)))
    (values (status:exit-val status) text)))

(define (run! program . arguments)
  "Run PROGRAM with ARGUMENTS and refuse with a sentence when it exits non-zero."
  (let ((status (apply system* program arguments)))
    (unless (eqv? status 0)
      (refuse "~a exited with status ~a" program status))
    status))

(define (trimmed text)
  (string-trim-both (or text "")))

;; ====== The version, and the copies that must agree ======

;; A table header in Cargo.toml, e.g. `[workspace.package]'.
(define %table-header (make-regexp "^\\[([^][]*)\\]"))
;; The version line in that table.
(define %toml-version (make-regexp "^version[ \t]*=[ \t]*\"([^\"]*)\""))
;; The package's version in guix.scm.
(define %guix-version (make-regexp "\\(version \"([^\"]*)\"\\)"))
;; The package's version in default.nix: `version = "1.2.3";' -- the one
;; `maak nix-package' compares the built launcher's `--version' with, so a
;; bump that forgot it is a Nix package that refuses its own program.
(define %nix-version (make-regexp "version[ \t]*=[ \t]*\"([^\"]*)\";"))

(define (cargo-version)
  "Return the version `[workspace.package]' in Cargo.toml names, or #f."
  (let ((text (read-text (repo-path "Cargo.toml"))))
    (and text
      (let loop ((lines (string-split text #\newline)) (in-package? #f))
        (cond
          [(null? lines) #f]
          [(string-prefix? "[" (string-trim-both (car lines)))
           (let ((header (regexp-exec %table-header (string-trim-both (car lines)))))
             (loop (cdr lines)
                   (and header (string=? (match:substring header 1) "workspace.package"))))]
          [(and in-package? (regexp-exec %toml-version (car lines)))
           => (lambda (match) (match:substring match 1))]
          [else (loop (cdr lines) in-package?)])))))

(define (core-version)
  "Return the version `(anansi api)' reports (`%version' in its source), or #f."
  (let* ((text (read-text (repo-path "core/anansi/api.scm")))
         (start (and text (string-contains text "(define %version")))
         (open (and start (string-contains text "\"" start)))
         (close (and open (string-contains text "\"" (+ open 1)))))
    (and close (substring text (+ open 1) close))))

(define (guix-version)
  "Return the version the Guix package names, or #f."
  (let* ((text (read-text (repo-path "guix.scm")))
         (match (and text (regexp-exec %guix-version text))))
    (and match (match:substring match 1))))

(define (nix-version)
  "Return the version the Nix package names, or #f.

`default.nix' carries the same number as `Cargo.toml' and `guix.scm' because
`maak nix-package' compares the built launcher's `--version' with it: a bump that
forgot this copy is a Nix package that refuses its own program."
  (let* ((text (read-text (repo-path "default.nix")))
         (match (and text (regexp-exec %nix-version text))))
    (and match (match:substring match 1))))

(define (debian-version)
  "Return the upstream version the Debian changelog names, or #f.

The changelog's first line is `anansi (1.2.3-1) unstable; urgency=medium': the
upstream version is what comes before the Debian revision, because the package
version as Debian spells it carries a `-revision' the core's `anansi-version'
does not.  A bump that forgot this copy is a Debian package whose version
disagrees with the launcher `maak debian-package' smokes."
  (let* ((text (read-text (repo-path "packaging/debian/anansi/debian/changelog")))
         (line (and text
                 (find (lambda (line) (string-prefix? "anansi (" line))
                       (string-split text #\newline)))))
    (and line
      (let* ((open (string-contains line "("))
             (close (string-contains line ")"))
             (full (and open close (> close open)
                     (substring line (+ open 1) close)))
             (parts (and full (string-split full #\-))))
        (and parts
          (let loop ((rest parts) (acc '()))
            (if (null? (cdr rest))
              (string-join (reverse acc) "-")
              (loop (cdr rest) (cons (car rest) acc)))))))))

(define (void-version)
  "Return the version the Void template names, or #f.

The template's `version=' line is what `maak void-package' looks for in the
.xbps package it builds, so a bump that forgot this copy is a Void package
whose filename names another version than the launcher inside it."
  (let* ((text (read-text (repo-path "packaging/void/anansi/template")))
         (line (and text
                 (find (lambda (line) (string-prefix? "version=" line))
                       (string-split text #\newline)))))
    (and line (string-trim-both (substring line (string-length "version="))))))

(define (flatpak-version)
  "Return the release version the Flatpak's AppStream metadata names, or #f.

`packaging/flatpak/org.jointhefreeworld.anansi.metainfo.xml' lists the release
a catalogue shows in its `<releases>' element; a bump that forgot this copy is a
Flatpak whose metadata describes an older browser than the bundle carries, and
AppStream's validation asks for the newest release to be the installed version.
The first `<release version=\"...\">' line is the newest one."
  (let* ((text (read-text (repo-path "packaging/flatpak/org.jointhefreeworld.anansi.metainfo.xml")))
         ;; The value has to begin with a digit: the file's own commentary
         ;; spells the element out with a `...' placeholder, and a reader that
         ;; took any value would report the comment as the release.
         (match (and text (regexp-exec (make-regexp "<release version=\"([0-9][^\"]*)\"") text))))
    (and match (match:substring match 1))))

(define (emacs-version)
  "Return the version the Emacs client reports, or #f when its two copies disagree.

`editors/emacs/anansi-client.el' reports its version in the package header and
in the `anansi-client-version' constant its `hello' sends; a bump that changed
one and not the other is a client whose package metadata and handshake disagree,
and one that changed neither is a client claiming an older release than the
core it talks to."
  (let* ((text (read-text (repo-path "editors/emacs/anansi-client.el")))
         (match (and text
                  (regexp-exec (make-regexp
                                "defconst anansi-client-version \"([^\"]*)\"")
                               text)))
         (constant (and match (match:substring match 1)))
         (header-line (and text
                        (find (lambda (line)
                                (string-prefix? ";; Version:" line))
                              (string-split text #\newline))))
         (header (and header-line
                   (string-trim-both
                    (substring header-line (string-length ";; Version:"))))))
    (and constant (equal? constant header) constant)))

(define (git-head)
  "Return the full object name of HEAD, or #f when this is not a git checkout."
  (let-values (((status text) (capture "git" "-C" %repo "rev-parse" "HEAD")))
    (and (zero? status) (trimmed text))))

(define (tag-name version)
  (string-append "v" version))

(define (tag-commit version)
  "Return the commit the release's tag points at, or #f when there is no tag.

`git tag --list` is asked first because it exits 0 with no output when the tag
does not exist, while `rev-list` on a missing tag writes git's own fatal message
to the terminal; this check runs on every `release-check`, most of the time before
the tag exists, and a release task should not print an error it expects."
  (let-values (((status listed)
                (capture "git" "-C" %repo "tag" "--list" (tag-name version))))
    (if (or (not (zero? status)) (string-null? (trimmed listed)))
      #f
      (let-values (((status text)
                    (capture "git" "-C" %repo "rev-list" "-n" "1" (tag-name version))))
        (and (zero? status) (trimmed text))))))

(define (dirty-files)
  "Return the working tree's changed or untracked paths, as a list."
  (let-values (((status text)
                (capture "git" "-C" %repo "status" "--porcelain" "--untracked-files=all")))
    (if (or (not (zero? status)) (string-null? (trimmed text)))
      '()
      (filter (lambda (line) (not (string-null? line)))
              (string-split text #\newline)))))

(define (release-notes-path)
  (repo-path "docs/release-notes.md"))

(define (release-notes-heading version)
  "Return the release-notes entry's heading for VERSION, or #f when there is none."
  (let ((text (read-text (release-notes-path))))
    (and text
      (find (lambda (line)
              (or (string-prefix? (string-append "# " (tag-name version) " ") line)
                (string=? line (string-append "# " (tag-name version)))))
            (string-split text #\newline)))))

(define (version-findings)
  "Return the sentences for every copy of the version that disagrees, or '()."
  (let ((cargo (cargo-version))
        (core (core-version))
        (guix (guix-version))
        (nix (nix-version))
        (debian (debian-version))
        (void (void-version))
        (flatpak (flatpak-version))
        (emacs (emacs-version)))
    (cond
      [(not cargo)
       (list "Cargo.toml names no version in [workspace.package]")]
      [else
        (append
         (if (equal? core cargo)
           '()
           (list (format #f "the core reports ~a and Cargo.toml names ~a"
                         (or core "no version") cargo)))
         (if (equal? guix cargo)
           '()
           (list (format #f "guix.scm names ~a and Cargo.toml names ~a"
                         (or guix "no version") cargo)))
         (if (equal? nix cargo)
           '()
           (list (format #f "default.nix names ~a and Cargo.toml names ~a"
                         (or nix "no version") cargo)))
         (if (equal? debian cargo)
           '()
           (list (format #f (string-append
                             "packaging/debian/anansi/debian/changelog "
                             "names ~a and Cargo.toml names ~a")
                         (or debian "no version") cargo)))
         (if (equal? void cargo)
           '()
           (list (format #f (string-append
                             "packaging/void/anansi/template "
                             "names ~a and Cargo.toml names ~a")
                         (or void "no version") cargo)))
         (if (equal? flatpak cargo)
           '()
           (list (format #f (string-append
                             "packaging/flatpak/org.jointhefreeworld.anansi.metainfo.xml "
                             "names release ~a and Cargo.toml names ~a")
                         (or flatpak "no version") cargo)))
         (if (equal? emacs cargo)
           '()
           (list (format #f (string-append
                             "editors/emacs/anansi-client.el "
                             "names ~a and Cargo.toml names ~a")
                         (or emacs "no version") cargo)))
         (if (release-notes-heading cargo)
           '()
           (list (format #f "docs/release-notes.md has no entry for v~a" cargo)))
         ;; A tag for this version, when there is one, has to name this commit:
         ;; a tag that points somewhere else is the disagreement the issue names.
         (let ((tagged (tag-commit cargo))
               (head (git-head)))
           (if (and tagged head (not (equal? tagged head)))
             (list (format #f "the tag ~a points at ~a, and HEAD is ~a"
                           (tag-name cargo)
                           (substring tagged 0 (min 12 (string-length tagged)))
                           (substring head 0 (min 12 (string-length head)))))
             '())))])))

(define (check)
  "Refuse when the version copies disagree; return the version otherwise."
  (let* ((findings (version-findings))
         (version (cargo-version)))
    (unless (null? findings)
      (for-each (lambda (finding)
                  (format (current-error-port) "release: ~a~%" finding))
                findings)
      (refuse "the version copies disagree (~a finding~a)"
              (length findings) (if (= 1 (length findings)) "" "s")))
    (format #t (string-append "release: version ~a agrees in Cargo.toml, "
                              "core/anansi/api.scm, guix.scm, default.nix, "
                              "packaging/debian/anansi/debian/changelog, "
                              "packaging/void/anansi/template, "
                              "packaging/flatpak/org.jointhefreeworld.anansi.metainfo.xml, "
                              "editors/emacs/anansi-client.el and "
                              "docs/release-notes.md~%")
            version)
    version))

(define (require-clean-tree! action)
  (let ((dirty (dirty-files)))
    (unless (null? dirty)
      (format (current-error-port) "release: the working tree is not clean:~%")
      (for-each (lambda (line)
                  (format (current-error-port) "  ~a~%" line))
                dirty)
      (refuse "~a runs from a commit, and these paths are not in one" action))))

;; ====== The release-notes entry, as Markdown ======

(define (release-notes-entry version)
  "Return the lines of the release-notes entry for VERSION, heading included."
  (let ((lines (string-split (or (read-text (release-notes-path)) "") #\newline)))
    ;; Drop everything before the entry's heading.
    (let loop ((rest lines))
      (cond
        [(null? rest) '()]
        [(or (string-prefix? (string-append "# " (tag-name version) " ") (car rest))
           (string=? (car rest) (string-append "# " (tag-name version))))
         ;; Collect until the next top-level heading (`# ...').
         (let collect ((rest rest) (kept '()))
           (cond
             [(null? rest) (reverse kept)]
             [(and (pair? kept) (string-prefix? "# " (car rest))) (reverse kept)]
             [else (collect (cdr rest) (cons (car rest) kept))]))]
        [else (loop (cdr rest))]))))

;; A heading one level deeper, so the entry's `# v1.1.16 ...' is the release
;; body's `## v1.1.16 ...' and its `## ...' sections become `### ...' -- the
;; shape every release on the forge has carried.  Fenced code is left alone: a
;; shell comment that starts with `#' is not a heading.
(define (entry-as-body lines)
  (let loop ((rest lines) (in-fence? #f) (kept '()))
    (if (null? rest)
      (reverse kept)
      (let ((line (car rest)))
        (cond
          [(string-prefix? "```" (string-trim line))
           (loop (cdr rest) (not in-fence?) (cons line kept))]
          [(and (not in-fence?) (regexp-exec (make-regexp "^#+ ") line))
           (loop (cdr rest) in-fence? (cons (string-append "#" line) kept))]
          [else (loop (cdr rest) in-fence? (cons line kept))])))))

(define (notes-markdown version)
  (let* ((entry (release-notes-entry version))
         (text (string-join (entry-as-body entry) "\n")))
    ;; One trailing newline, and no blank run at the end.
    (string-append (string-trim-both text) "\n")))

(define (tag-subject version)
  "Return the tag's one-line subject from the notes heading."
  (let* ((heading (or (release-notes-heading version)
                    (refuse "no release-notes heading for ~a" (tag-name version))))
         (subject (substring heading 2))
         (dash (string-contains subject " -- ")))
    (if dash
      (string-append (substring subject 0 dash) ": " (substring subject (+ dash 4)))
      subject)))

(define (tag-body version)
  "Return the tag's paragraph(s): the entry's prose before its first section, as text.

The notes are Markdown, so the body is the prose as written: the entry's lines
after its heading up to the first `## ' section.  Code fences inside it stay as
they are."
  (let loop ((rest (if (pair? (release-notes-entry version))
                     (cdr (release-notes-entry version))
                     '()))
             (kept '()))
    (cond
      [(null? rest) (string-join (reverse kept) "\n")]
      [(string-prefix? "## " (car rest)) (string-join (reverse kept) "\n")]
      [else (loop (cdr rest) (cons (car rest) kept))])))

;; ====== The artifacts ======

(define (artifact-names version)
  (let ((stem (string-append "anansi-" version)))
    (list (string-append stem ".tar.gz")
          (string-append stem ".sbom.json")
          (string-append stem ".notes.md")
          (string-append stem ".manifest.json"))))

;; The sha256 digest is one token of the output, not a fixed column: `sha256sum'
;; and `shasum -a 256' write `<hex>  <path>', while `openssl dgst -sha256' writes
;; `SHA256(<path>)= <hex>'.  Reading the 64 hex digits lets one reader cover all
;; three, and the three are tried in that order because coreutils' `sha256sum' is
;; what the gate's environment has, macOS ships `shasum' instead, and a minimal
;; image with neither usually has `openssl'.
(define %sha256-program
  "if command -v sha256sum >/dev/null 2>&1; then exec sha256sum \"$1\";
elif command -v shasum >/dev/null 2>&1; then exec shasum -a 256 \"$1\";
elif command -v openssl >/dev/null 2>&1; then exec openssl dgst -sha256 \"$1\";
else exit 127; fi")

(define (sha256-token text)
  "Return the 64-hex-digit token in TEXT, or #f when there is none."
  (find (lambda (token)
          (and (= (string-length token) 64)
            (string-every char-set:hex-digit token)))
        (string-tokenize text)))

(define (sha256-of path)
  "Return the sha256 of PATH's bytes as lowercase hex, without the file name.

The digest is computed by sha256sum when it is on PATH, by shasum -a 256 when it
is not (macOS ships it), and by openssl dgst -sha256 otherwise.  A machine with
none of the three is refused by name."
  (let-values (((status text)
                (capture "sh" "-c" %sha256-program "sh" path)))
    (let ((digest (sha256-token text)))
      (unless (and (zero? status) digest)
        (refuse "no sha256 program could read ~a (tried sha256sum, shasum and openssl)"
                path))
      digest)))

(define (file-bytes path)
  (stat:size (stat path)))

(define (source-tarball version directory)
  "Write the tree at HEAD as a reproducible tarball, and return its path."
  (let* ((name (string-append "anansi-" version ".tar.gz"))
         (path (string-append directory "/" name))
         ;; `git archive' stamps every entry with the commit's timestamp and
         ;; sorts the tree; `gzip -n' writes no name and no clock, so the bytes
         ;; are a function of the commit alone.
         (script (string-append
                  "git -C \"$1\" archive --format=tar --prefix=\"$2/\" HEAD | "
                  "gzip -n -9 > \"$3\"")))
    (run! "sh" "-c" script "sh" %repo (string-append "anansi-" version) path)
    path))

;; The first double-quoted value on LINE, or #f when there is none.  Cargo.lock
;; writes `version = 3' at the top (a schema number, not a string) beside the
;; packages' `version = "1.2.3"', so a reader that assumed quotes would refuse
;; the lockfile's own header.
(define (quoted-value line)
  (let* ((open (string-index line #\"))
         (close (and open (string-index line #\" (+ open 1)))))
    (and close (substring line (+ open 1) close))))

;; One `[[package]]' block of Cargo.lock: its name, version and checksum, or #f
;; for a block without a checksum (a workspace member has none).
(define (cargo-lock-checksums)
  "Return an alist of ((name . version) . checksum) from Cargo.lock."
  (let ((text (read-text (repo-path "Cargo.lock"))))
    (if text
      (let loop ((lines (string-split text #\newline)) (name #f) (version #f)
                 (checksum #f) (kept '()))
        (define (flush)
          (if (and name version checksum)
            (cons (cons (cons name version) checksum) kept)
            kept))
        (cond
          [(null? lines) (reverse (flush))]
          [(string=? (string-trim-both (car lines)) "[[package]]")
           (loop (cdr lines) #f #f #f (flush))]
          [(string-prefix? "name = " (string-trim-both (car lines)))
           (loop (cdr lines)
                 (quoted-value (car lines))
                 version checksum kept)]
          [(string-prefix? "version = " (string-trim-both (car lines)))
           (loop (cdr lines)
                 name
                 (quoted-value (car lines))
                 checksum kept)]
          [(string-prefix? "checksum = " (string-trim-both (car lines)))
           (loop (cdr lines)
                 name version
                 (quoted-value (car lines))
                 kept)]
          [else (loop (cdr lines) name version checksum kept)]))
      '())))

(define (sbom-components version)
  "Return the SBOM's components: every cargo package and the pinned siblings."
  (let-values (((status text)
                (capture "cargo" "metadata" "--locked" "--format-version" "1"
                         "--manifest-path" (repo-path "Cargo.toml"))))
    (unless (zero? status)
      (refuse "cargo metadata could not read the workspace"))
    (let* ((metadata (json-string->scm text))
           (packages (assoc-ref metadata "packages"))
           (checksums (cargo-lock-checksums))
           (crates
            (map (lambda (package)
                   (let* ((name (assoc-ref package "name"))
                          (package-version (assoc-ref package "version"))
                          (license (assoc-ref package "license"))
                          (checksum (assoc-ref checksums
                                               (cons name package-version)))
                          (purl (format #f "pkg:cargo/~a@~a" name package-version)))
                     (append
                      (list (cons "type" "library")
                            (cons "bom-ref" purl)
                            (cons "name" name)
                            (cons "version" package-version)
                            (cons "purl" purl))
                      (if (and license (not (string-null? license)))
                        (list (cons "licenses"
                                    (vector (list (cons "expression" license)))))
                        '())
                      (if checksum
                        (list (cons "properties"
                                    (vector (list (cons "name" "checksum")
                                                  (cons "value" checksum)))))
                        '()))))
                 (vector->list packages)))
           (siblings
            (map (lambda (pin)
                   (let ((name (pin-name pin))
                         (tag (pin-tag pin))
                         (purl (format #f "pkg:generic/~a@~a" (pin-name pin) (pin-tag pin))))
                     (list (cons "type" "library")
                           (cons "bom-ref" purl)
                           (cons "name" name)
                           (cons "version" tag)
                           (cons "purl" purl)
                           (cons "externalReferences"
                                 (vector (list (cons "type" "vcs")
                                               (cons "url" (pin-url pin)))))
                           (cons "properties"
                                 (vector
                                  (list (cons "name" "commit")
                                        (cons "value" (pin-commit pin)))
                                  (list (cons "name" "pin")
                                        (cons "value" tag)))))))
                 (sibling-pins))))
      ;; Sorted by name then version, so two runs -- and two machines -- emit
      ;; the same bytes whatever order cargo or the pin file listed them in.
      (sort (append crates siblings)
            (lambda (left right)
              (let ((left-name (assoc-ref left "name"))
                    (right-name (assoc-ref right "name"))
                    (left-version (assoc-ref left "version"))
                    (right-version (assoc-ref right "version")))
                (or (string<? left-name right-name)
                  (and (string=? left-name right-name)
                    (string<? left-version right-version)))))))))

(define (sbom-document version)
  "Return the CycloneDX 1.5 document for VERSION as a value."
  (let ((commit (or (git-head) "unknown")))
    (list (cons "bomFormat" "CycloneDX")
          (cons "specVersion" "1.5")
          (cons "version" 1)
          (cons "metadata"
                (list (cons "tools"
                            (vector (list (cons "name" "anansi maak release")
                                          (cons "version" version))))
                      (cons "component"
                            (list (cons "type" "application")
                                  (cons "bom-ref" (format #f "anansi@~a" version))
                                  (cons "name" "anansi")
                                  (cons "version" version)
                                  (cons "purl" (format #f "pkg:generic/anansi@~a" version))))
                      (cons "properties"
                            (vector (list (cons "name" "commit")
                                          (cons "value" commit))
                                    (list (cons "name" "source")
                                          (cons "value" "https://github.com/jjba23/anansi"))))))
          (cons "components" (list->vector (sbom-components version))))))

(define (write-sbom! version directory)
  (let* ((name (string-append "anansi-" version ".sbom.json"))
         (path (string-append directory "/" name)))
    (write-text! path
                 (string-append (scm->json-string (sbom-document version) #:pretty #t)
                                "\n"))
    path))

(define (write-notes! version directory)
  (let* ((name (string-append "anansi-" version ".notes.md"))
         (path (string-append directory "/" name)))
    (write-text! path (notes-markdown version))
    path))

(define (write-manifest! version directory artifacts)
  "Write the manifest naming ARTIFACTS (path list) under DIRECTORY."
  (let* ((name (string-append "anansi-" version ".manifest.json"))
         (path (string-append directory "/" name))
         (entries
          (map (lambda (artifact)
                 (list (cons "name" (basename artifact))
                       (cons "bytes" (file-bytes artifact))
                       (cons "sha256" (sha256-of artifact))))
               artifacts)))
    (write-text! path
                 (string-append
                  (scm->json-string
                   (list (cons "version" version)
                         (cons "commit" (or (git-head) "unknown"))
                         (cons "tag" (tag-name version))
                         (cons "artifacts" (list->vector entries)))
                   #:pretty #t)
                  "\n"))
    path))

(define (basename path)
  (car (reverse (string-split path #\/))))

(define (emit-artifacts version directory)
  "Write one complete set of artifacts for VERSION into DIRECTORY."
  (run! "mkdir" "-p" directory)
  (let* ((tarball (source-tarball version directory))
         (sbom (write-sbom! version directory))
         (notes (write-notes! version directory))
         (manifest (write-manifest! version directory (list tarball sbom notes))))
    (map basename (list tarball sbom notes manifest))))

(define (sorted-files directory)
  "Return the file names DIRECTORY holds, sorted, without `.` and `..`."
  (sort (scandir directory (lambda (name) (not (member name '("." "..")))))
        string<?))

(define (clear-directory! directory)
  (when (file-exists? directory)
    (run! "rm" "-rf" directory))
  (run! "mkdir" "-p" directory))

(define (compare-artifacts! left right)
  "Refuse unless LEFT and RIGHT hold the same files, byte for byte."
  (let ((left-files (sorted-files left))
        (right-files (sorted-files right)))
    (unless (equal? left-files right-files)
      (refuse "the two dry runs wrote different files: ~s and ~s" left-files right-files))
    (for-each (lambda (name)
                (let ((first (string-append left "/" name))
                      (second (string-append right "/" name)))
                  (unless (string=? (sha256-of first) (sha256-of second))
                    (refuse "the two dry runs disagree about ~a (~a and ~a)"
                            name (sha256-of first) (sha256-of second)))))
              left-files)
    left-files))

(define (dry-run version)
  "Write the artifacts twice and require them to be identical."
  (require-clean-tree! "the dry run")
  (let* ((base (repo-path "reports/release"))
         (first (string-append base "/dry-run-a"))
         (second (string-append base "/dry-run-b"))
         (published (string-append base (string-append "/anansi-" version))))
    (clear-directory! first)
    (clear-directory! second)
    (emit-artifacts version first)
    (emit-artifacts version second)
    (let ((compared (compare-artifacts! first second)))
      ;; Keep the canonical set where `cut' and `publish' find it.
      (clear-directory! published)
      (for-each (lambda (name)
                  (run! "cp" (string-append first "/" name)
                        (string-append published "/" name)))
                compared)
      (format #t "release: dry run of ~a at commit ~a wrote the same ~a artifact~a twice:~%"
              (tag-name version)
              (substring (or (git-head) "unknown") 0 12)
              (length compared)
              (if (= 1 (length compared)) "" "s"))
      (for-each (lambda (name)
                  (let ((path (string-append published "/" name)))
                    (format #t "  ~a  ~a bytes  sha256:~a~%"
                            name (file-bytes path) (sha256-of path))))
                (sort compared string<?))
      published)))

;; ====== Cutting the tag ======

(define (cut version)
  "Check, dry-run, and create the annotated tag for VERSION."
  (let* ((head (or (git-head) (refuse "this is not a git checkout")))
         (existing (tag-commit version))
         (message-path (repo-path "reports/release"
                                  (format #f "tag-~a.txt" (tag-name version)))))
    (dry-run version)
    (cond
      [(and existing (string=? existing head))
       (format #t "release: the tag ~a already points at HEAD (~a)~%"
               (tag-name version) (substring head 0 12))]
      [existing
        (refuse "the tag ~a points at ~a, not at HEAD (~a)"
                (tag-name version)
                (substring existing 0 12)
                (substring head 0 12))]
      [else
        (let* ((subject (tag-subject version))
               (body (string-trim-both (tag-body version)))
               (message (if (string-null? body)
                          (string-append subject "\n")
                          (string-append subject "\n\n" body "\n"))))
          (write-text! message-path message)
          (run! "git" "-C" %repo "tag" "-a" (tag-name version) "-F" message-path)
          (format #t "release: created the annotated tag ~a~%  ~a~%"
                  (tag-name version) subject))])
    (format #t "release: notes are in ~a~%"
            (repo-path "reports/release" (string-append "anansi-" version)
                       (format #f "anansi-~a.notes.md" version)))
    (tag-name version)))

;; ====== Publishing ======

(define (published? version)
  (let-values (((status _text)
                (capture "gh" "release" "view" (tag-name version) "--json" "tagName")))
    (zero? status)))

(define (publish version)
  "Push the trunk and the tag, and create the GitHub release with the notes."
  (let ((tag (tag-name version))
        (notes (repo-path "reports/release" (string-append "anansi-" version)
                          (format #f "anansi-~a.notes.md" version)))
        (subject (tag-subject version)))
    (require-clean-tree! "publish")
    (let ((head (or (git-head) (refuse "this is not a git checkout")))
          (tagged (tag-commit version)))
      (unless (and tagged (string=? tagged head))
        (refuse "the tag ~a does not point at HEAD; run `maak release` first" tag)))
    (when (published? version)
      (refuse "the release ~a is already published" tag))
    (unless (file-exists? notes)
      (dry-run version))
    (run! "git" "-C" %repo "push" "origin" "trunk")
    (run! "git" "-C" %repo "push" "origin" tag)
    (run! "gh" "release" "create" tag
          "--target" "trunk"
          "--title" subject
          "--notes-file" notes)
    (format #t "release: published ~a~%" tag)
    tag))

;; ====== The command line ======

(define (main arguments)
  (let ((command (if (pair? arguments) (car arguments) "check")))
    (cond
      [(string=? command "check") (check) (exit 0)]
      [(string=? command "dry-run") (dry-run (check)) (exit 0)]
      [(string=? command "cut") (cut (check)) (exit 0)]
      [(string=? command "publish") (publish (check)) (exit 0)]
      [else
        (refuse "unknown command ~s (expected check, dry-run, cut or publish)" command)])))

(main (cdr (command-line)))
