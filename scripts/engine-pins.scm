;; anansi -- the engine pins, checked and upgraded in one place
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The browser ships three engines and each one names a version in more than
;; one place: Chromium's CEF distribution is pinned in `cef.scm`, `cef.nix`, the
;; adapter's `distribution.rs` and the `cef`/`cef-dll-sys` crates; WebKitGTK is
;; the `webkit6` binding crate (the system library itself is probed at run time);
;; Servo is the exact `servo` crate pin and `SERVO_VERSION`.  A bump done by
;; hand could update the crate and forget the recipe, or the recipe and forget
;; the doctor's constant -- exactly the drift ADR-058's lock-file test caught for
;; CEF alone.
;;
;; This script is the one place that checks those copies agree and the one place
;; that upgrades them:
;;
;;   guile scripts/engine-pins.scm check
;;   guile scripts/engine-pins.scm update
;;
;; `check` is offline and is a step of `maak ci`.  `update` asks crates.io for
;; the latest `cef`, `servo` and `webkit6`, takes the CEF release the newest
;; `cef` crate pins from the CEF index, downloads that archive to hash it (or
;; uses the file named by `ANANSI_CEF_ARCHIVE`), rewrites every copy, and runs
;; `cargo update` so the Rust dependencies are current too.  A maintainer never
;; edits a version by hand.
;;
;; Exit status: 0 when the step succeeded, 1 when it refused with a sentence.

(use-modules (ice-9 format)
             (ice-9 popen)
             (ice-9 regex)
             (ice-9 textual-ports)
             (json)
             (rnrs arithmetic bitwise)
             (rnrs bytevectors)
             (srfi srfi-1)
             (srfi srfi-11)
             (srfi srfi-13))

;; ====== Refusing with a sentence ======

(define (refuse message . arguments)
  (format (current-error-port) "engines: ~a~%" (apply format #f message arguments))
  (exit 1))

;; ====== Where the tree is ======

(define %repo
  (canonicalize-path (string-append (dirname (current-filename)) "/..")))

(define (repo-path . parts)
  (string-join (cons %repo parts) "/"))

(define (read-text path)
  "Return PATH's whole text, or #f when there is no such file."
  (and (file-exists? path)
    (call-with-input-file path
      (lambda (port)
        (set-port-encoding! port "UTF-8")
        (get-string-all port)))))

(define (write-text! path text)
  "Write TEXT to PATH as UTF-8."
  (call-with-output-file path
    (lambda (port)
      (set-port-encoding! port "UTF-8")
      (display text port))))

;; ====== Running programs ======

(define (capture program . arguments)
  "Run PROGRAM with ARGUMENTS; answer its exit status and standard output."
  (let* ((port (apply open-pipe* OPEN_READ program arguments))
         (text (get-string-all port))
         (status (close-pipe port)))
    (values (status:exit-val status) text)))

(define (run! program . arguments)
  "Run PROGRAM with ARGUMENTS and refuse with a sentence on a non-zero exit."
  (let ((status (apply system* program arguments)))
    (unless (eqv? status 0)
      (refuse "~a exited with status ~a" program status))
    status))

(define (trimmed text)
  (string-trim-both (or text "")))

;; ====== Reading and writing a pin ======

(define (extract path pattern what)
  "Return the first regexp group of PATTERN in PATH, or refuse naming WHAT."
  (let* ((text (read-text (repo-path path)))
         (match (and text (regexp-exec (make-regexp pattern) text))))
    (or (and match (match:substring match 1))
      (refuse "~a names no ~a (looked for ~a)" path what pattern))))

(define (substitute path pattern replacement)
  "Replace the first match of PATTERN's group 1 in PATH with REPLACEMENT."
  (let* ((full (repo-path path))
         (text (read-text full))
         (regexp (make-regexp pattern)))
    (unless text
      (refuse "~a does not exist" path))
    (let ((match (regexp-exec regexp text)))
      (unless match
        (refuse "~a no longer has the shape ~a expects" path pattern))
      (write-text!
       full
       (string-append (substring text 0 (match:start match 1))
                      replacement
                      (substring text (match:end match 1)))))))

(define (replace-all-text text old new)
  "Replace every literal OLD in TEXT with NEW."
  (if (or (string-null? old) (string=? old new))
    text
    (let loop ((start 0) (parts '()))
      (let ((found (string-contains text old start)))
        (if (not found)
          (string-join (reverse (cons (substring text start) parts)) "")
          (loop (+ found (string-length old))
                (cons new (cons (substring text start found) parts))))))))

(define (replace-all path old new)
  "Replace every literal OLD with NEW in PATH, when OLD occurs."
  (when (and (not (string=? old new)) (not (string-null? old)))
    (let* ((full (repo-path path))
           (text (read-text full)))
      (when (and text (string-contains text old))
        (write-text! full (replace-all-text text old new))))))

;; ====== The CEF copies ======

(define (cef-pins)
  "Return the CEF pins as an alist, read from cef.scm."
  (list
   (cons 'version (extract "cef.scm" "define %cef-version \"([^\"]*)\"" "version"))
   (cons 'chromium (extract "cef.scm" "define %cef-chromium \"([^\"]*)\"" "chromium"))
   (cons 'commit (extract "cef.scm" "define %cef-commit \"([^\"]*)\"" "commit"))
   (cons 'sha256 (extract "cef.scm" "define %cef-sha256\n  \"([^\"]*)\"" "sha256"))
   (cons 'sha1 (extract "cef.scm" "define %cef-sha1\n  \"([^\"]*)\"" "sha1"))))

(define (cef-nix-pins)
  "Return the CEF pins as an alist, read from cef.nix."
  (list
   (cons 'version (extract "cef.nix" "  version = \"([^\"]*)\";" "version"))
   (cons 'chromium (extract "cef.nix" "  chromium = \"([^\"]*)\";" "chromium"))
   (cons 'commit (extract "cef.nix" "  commit = \"([^\"]*)\";" "commit"))
   (cons 'hash (extract "cef.nix" "    hash = \"(sha256-[^\"]*)\";" "hash"))
   (cons 'sha1 (extract "cef.nix" "  sha1 = \"([^\"]*)\";" "sha1"))))

(define (cef-adapter-pins)
  "Return the CEF constants the adapter and doctor report."
  (list
   (cons 'version (extract "host/crates/engine-chromium-cef/src/distribution.rs"
                           "pub const PINNED_VERSION: &str = \"([^\"]*)\";"
                           "PINNED_VERSION"))
   (cons 'chromium (extract "host/crates/engine-chromium-cef/src/distribution.rs"
                            "pub const PINNED_CHROMIUM_VERSION: &str = \"([^\"]*)\";"
                            "PINNED_CHROMIUM_VERSION"))
   (cons 'minimum (extract "host/crates/engine-chromium-cef/src/distribution.rs"
                           "pub const MINIMUM_VERSION: &str = \"([^\"]*)\";"
                           "MINIMUM_VERSION"))))

(define (cef-crate-requirement)
  "Return the version requirement on the cef crate."
  (extract "host/crates/engine-chromium-cef/Cargo.toml"
           "cef = \\{ version = \"([^\"]*)\""
           "cef crate requirement"))

(define (major-of version)
  "Return VERSION's first component."
  (car (string-split version #\.)))

;; ====== The other engine pins ======

(define (servo-pins)
  "Return the Servo pins: the exact workspace pin and SERVO_VERSION."
  (list
   (cons 'cargo (extract "Cargo.toml"
                         "servo = \\{ version = \"=([^\"]*)\""
                         "servo workspace pin"))
   (cons 'constant (extract "host/crates/engine-servo/src/lib.rs"
                            "pub const SERVO_VERSION: &str = \"([^\"]*)\";"
                            "SERVO_VERSION"))))

(define (webkit-pins)
  "Return the WebKit binding pin and the GTK binding specs."
  (list
   (cons 'webkit6 (extract "host/crates/engine-webkit/Cargo.toml"
                           "webkit6 = \\{ version = \"([^\"]*)\""
                           "webkit6 pin"))
   (cons 'gtk4-webkit (extract "host/crates/engine-webkit/Cargo.toml"
                               "gtk4 = \\{ version = \"([^\"]*)\""
                               "engine-webkit gtk4 specification"))
   (cons 'gtk4-chrome (extract "host/crates/chrome/Cargo.toml"
                               "gtk4 = \\{ version = \"([^\"]*)\""
                               "chrome gtk4 specification"))))

;; ====== Reading Cargo.lock ======

(define (lock-version package)
  "Return PACKAGE's version from Cargo.lock, or #f."
  (let ((text (read-text (repo-path "Cargo.lock"))))
    (if (not text)
      #f
      (let loop ((lines (string-split text #\newline)) (current #f) (version #f))
        (cond
          [(null? lines)
           (and (equal? current package) version)]
          [(string=? (trimmed (car lines)) "[[package]]")
           (if (and (equal? current package) version)
             version
             (loop (cdr lines) #f #f))]
          [(string-prefix? "name = " (trimmed (car lines)))
           (let* ((line (trimmed (car lines)))
                  (open (string-index line #\"))
                  (close (and open (string-index line #\" (+ open 1))))
                  (name (and close (substring line (+ open 1) close))))
             (loop (cdr lines) name version))]
          [(string-prefix? "version = " (trimmed (car lines)))
           (let* ((line (trimmed (car lines)))
                  (open (string-index line #\"))
                  (close (and open (string-index line #\" (+ open 1))))
                  (found (and close (substring line (+ open 1) close))))
             (loop (cdr lines) current found))]
          [else (loop (cdr lines) current version)])))))

(define (cef-lock-version)
  "Return the CEF distribution version the cef/cef-dll-sys crates pin."
  (let ((crate (or (lock-version "cef") (refuse "Cargo.lock has no cef crate")))
        (sys (or (lock-version "cef-dll-sys")
               (refuse "Cargo.lock has no cef-dll-sys crate"))))
    (unless (string=? crate sys)
      (refuse "Cargo.lock pins cef ~a and cef-dll-sys ~a" crate sys))
    (let ((plus (string-index crate #\+)))
      (unless plus
        (refuse "the cef crate's version ~a names no CEF distribution after `+'" crate))
      (substring crate (1+ plus) (string-length crate)))))

;; ====== Hex, Nix base32 and SRI base64 ======
;;
;; `cef.scm` spells the archive's SHA-256 in Nix's base32 (what Guix writes),
;; while `cef.nix` spells the same digest as a SRI `sha256-…` base64.  The two
;; must be the same bytes, so the checker encodes and decodes both itself rather
;; than trusting that an updater wrote them together.

(define %nix-base32-alphabet "0123456789abcdfghijklmnpqrsvwxyz")
(define %base64-alphabet
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

(define (hex->bytes hex)
  (let* ((length (quotient (string-length hex) 2))
         (bytes (make-bytevector length 0)))
    (do ((index 0 (+ index 1)))
        ((>= index length) bytes)
      (let ((pair (substring hex (* index 2) (+ (* index 2) 2))))
        (bytevector-u8-set! bytes index (string->number pair 16))))))

(define (byte->hex value)
  (let ((text (number->string value 16)))
    (if (= (string-length text) 1) (string-append "0" text) text)))

(define (bytes->hex bytes)
  (let loop ((index 0) (parts '()))
    (if (= index (bytevector-length bytes))
      (string-join (reverse parts) "")
      (loop (1+ index) (cons (byte->hex (bytevector-u8-ref bytes index)) parts)))))

(define (nix-base32-encode bytes)
  "Encode BYTES as Nix/Guix base32, the spelling `cef.scm' carries."
  (let* ((size (bytevector-length bytes))
         (length (quotient (+ (* 8 size) 4) 5))
         (out (make-string length #\0)))
    (do ((index 0 (+ index 1)))
        ((>= index length) out)
      (let* ((bit (* index 5))
             (byte (quotient bit 8))
             (shift (modulo bit 8))
             (low (bytevector-u8-ref bytes byte))
             (high (if (< (+ byte 1) size)
                     (bytevector-u8-ref bytes (+ byte 1))
                     0))
             (value (bitwise-and
                     (bitwise-ior (ash low (- shift))
                                  (ash high (- 8 shift)))
                     #x1f)))
        (string-set! out (- length index 1)
                     (string-ref %nix-base32-alphabet value))))))

(define (nix-base32-decode text)
  "Decode Nix/Guix base32 TEXT to a bytevector, or #f when it is malformed."
  (let* ((length (string-length text))
         (size (quotient (* length 5) 8))
         (bytes (make-bytevector size 0)))
    (let loop ((index 0))
      (if (>= index length)
        bytes
        (let* ((character (string-ref text (- length index 1)))
               (value (string-index %nix-base32-alphabet character)))
          (if (not value)
            #f
            (let* ((bit (* index 5))
                   (byte (quotient bit 8))
                   (shift (modulo bit 8))
                   (low (bitwise-and (ash value shift) #xff))
                   (high (ash value (- shift 8))))
              (when (< byte size)
                (bytevector-u8-set! bytes byte
                                    (bitwise-ior
                                     (bytevector-u8-ref bytes byte) low)))
              (when (and (< (+ byte 1) size) (>= (+ shift 5) 8))
                (bytevector-u8-set! bytes (+ byte 1)
                                    (bitwise-ior
                                     (bytevector-u8-ref bytes (+ byte 1))
                                     (bitwise-and high #xff))))
              (loop (1+ index)))))))))

(define (base64-encode bytes)
  "Encode BYTES as standard base64, without newlines."
  (let loop ((index 0) (parts '()))
    (if (>= index (bytevector-length bytes))
      (apply string-append (reverse parts))
      (let* ((remaining (- (bytevector-length bytes) index))
             (b0 (bytevector-u8-ref bytes index))
             (b1 (if (> remaining 1) (bytevector-u8-ref bytes (+ index 1)) 0))
             (b2 (if (> remaining 2) (bytevector-u8-ref bytes (+ index 2)) 0))
             (n (bitwise-ior (ash b0 16) (ash b1 8) b2))
             (chars
              (list (string-ref %base64-alphabet (bitwise-and (ash n -18) #x3f))
                    (string-ref %base64-alphabet (bitwise-and (ash n -12) #x3f))
                    (if (> remaining 1)
                      (string-ref %base64-alphabet (bitwise-and (ash n -6) #x3f))
                      #\=)
                    (if (> remaining 2)
                      (string-ref %base64-alphabet (bitwise-and n #x3f))
                      #\=))))
        (loop (+ index 3) (cons (list->string chars) parts))))))

(define (base64-decode text)
  "Decode standard base64 TEXT to a bytevector, or #f when it is malformed."
  (let* ((clean (list->string
                 (filter (lambda (character)
                           (not (memv character '(#\newline #\return #\space #\tab))))
                         (string->list text))))
         (length (string-length clean)))
    (if (not (= 0 (modulo length 4)))
      #f
      (let ((output (make-bytevector (* (quotient length 4) 3) 0)))
        (let loop ((index 0) (out-index 0))
          (if (>= index length)
            (let ((result (make-bytevector out-index 0)))
              (bytevector-copy! output 0 result 0 out-index)
              result)
            (let* ((c0 (string-ref clean index))
                   (c1 (string-ref clean (+ index 1)))
                   (c2 (string-ref clean (+ index 2)))
                   (c3 (string-ref clean (+ index 3)))
                   (v0 (string-index %base64-alphabet c0))
                   (v1 (string-index %base64-alphabet c1))
                   (pad2 (char=? c2 #\=))
                   (pad3 (char=? c3 #\=))
                   (v2 (and (not pad2) (string-index %base64-alphabet c2)))
                   (v3 (and (not pad3) (string-index %base64-alphabet c3))))
              (if (or (not v0) (not v1)
                    (and (not pad2) (not v2))
                    (and (not pad3) (not v3))
                    (and pad2 (not pad3)))
                #f
                (let* ((n (bitwise-ior (ash v0 18) (ash v1 12)
                                       (ash (or v2 0) 6) (or v3 0)))
                       (count (if pad2 1 (if pad3 2 3))))
                  (bytevector-u8-set! output out-index
                                      (bitwise-and (ash n -16) #xff))
                  (when (> count 1)
                    (bytevector-u8-set! output (+ out-index 1)
                                        (bitwise-and (ash n -8) #xff)))
                  (when (> count 2)
                    (bytevector-u8-set! output (+ out-index 2)
                                        (bitwise-and n #xff)))
                  (loop (+ index 4) (+ out-index count)))))))))))

;; ====== The archive digest ======

(define %sha256-program
  "if command -v sha256sum >/dev/null 2>&1; then exec sha256sum \"$1\";
elif command -v shasum >/dev/null 2>&1; then exec shasum -a 256 \"$1\";
elif command -v openssl >/dev/null 2>&1; then exec openssl dgst -sha256 \"$1\";
else exit 127; fi")

(define (sha256-of-file path)
  "Return the lowercase SHA-256 hex digest of PATH's bytes."
  (let-values (((status text) (capture "sh" "-c" %sha256-program "sh" path)))
    (let ((token
           (and (zero? status)
             (find (lambda (candidate)
                     (and (= 64 (string-length candidate))
                       (string-match "^[0-9a-f]+$" candidate)))
                   (string-tokenize text)))))
      (or token (refuse "no sha256 program could hash ~a" path)))))

;; ====== The network: crates.io and the CEF index ======

(define %curl-agent "anansi-engine-pins/1 (https://github.com/jjba23/anansi)")

(define (fetch-url url)
  "Return URL's body, or refuse with a sentence."
  (let-values (((status text) (capture "curl" "-fsSL" "-A" %curl-agent url)))
    (unless (zero? status)
      (refuse "could not fetch ~a" url))
    text))

(define (json-ref object key)
  (and (list? object) (assoc-ref object key)))

(define (latest-crate name)
  "Return NAME's latest stable version from crates.io."
  (let* ((document (json-string->scm
                    (fetch-url (string-append "https://crates.io/api/v1/crates/" name))))
         (crate (json-ref document "crate"))
         (version (or (json-ref crate "max_stable_version")
                    (json-ref crate "max_version"))))
    (unless (string? version)
      (refuse "crates.io named no version for ~a" name))
    version))

(define (parse-cef-tag text)
  "Return (version commit chromium) from a CEF version string."
  (let* ((parts (string-split text #\+)))
    (if (or (< (length parts) 3)
          (not (string-prefix? "chromium-" (caddr parts))))
      (refuse "~a is not a CEF release tag" text)
      (list (car parts)
            (cadr parts)
            (substring (caddr parts) (string-length "chromium-"))))))

(define (cef-index-entry runtime)
  "Return the CEF index entry for RUNTIME on linux64."
  (let* ((index (json-string->scm (fetch-url "https://cef-builds.spotifycdn.com/index.json")))
         (linux (json-ref index "linux64"))
         (versions (vector->list (json-ref linux "versions")))
         (prefix (string-append runtime "+"))
         (matches (filter (lambda (entry)
                            (string-prefix? prefix (json-ref entry "cef_version")))
                          versions)))
    (if (null? matches)
      (refuse "the CEF index has no linux64 release ~a" runtime)
      (or (find (lambda (entry) (equal? (json-ref entry "channel") "stable")) matches)
          (car matches)))))

(define (cef-minimal-file entry)
  "Return ENTRY's linux64 minimal archive object."
  (let ((files (vector->list (json-ref entry "files"))))
    (or (find (lambda (file)
                (and (equal? (json-ref file "type") "minimal")
                  (string-contains (json-ref file "name") "linux64_minimal")))
              files)
      (refuse "the CEF release ~a has no linux64 minimal archive"
              (json-ref entry "cef_version")))))

;; ====== Checking every copy ======

(define (check)
  "Refuse when an engine pin disagrees across its copies."
  (let* ((cef (cef-pins))
         (nix (cef-nix-pins))
         (adapter (cef-adapter-pins))
         (servo (servo-pins))
         (webkit (webkit-pins))
         (version (assoc-ref cef 'version))
         (chromium (assoc-ref cef 'chromium))
         (commit (assoc-ref cef 'commit)))
    (let ((findings '()))
      (define (add! message . arguments)
        (set! findings (cons (apply format #f message arguments) findings)))
      (define (same! label left right)
        (unless (equal? left right)
          (add! "~a: ~a and ~a disagree" label (or left "nothing") (or right "nothing"))))

      ;; CEF copies
      (same! "CEF version" (assoc-ref nix 'version) version)
      (same! "Chromium version" (assoc-ref nix 'chromium) chromium)
      (same! "CEF commit" (assoc-ref nix 'commit) commit)
      (same! "CEF SHA-1" (assoc-ref nix 'sha1) (assoc-ref cef 'sha1))
      (same! "CEF PINNED_VERSION" (assoc-ref adapter 'version) version)
      (same! "CEF PINNED_CHROMIUM_VERSION" (assoc-ref adapter 'chromium) chromium)
      (same! "CEF MINIMUM_VERSION" (assoc-ref adapter 'minimum)
             (string-append (major-of version) ".0.0"))
      (same! "cef crate requirement" (cef-crate-requirement) (major-of version))
      (same! "Cargo.lock CEF pin" (cef-lock-version) version)
      (same! "Chromium major" (major-of chromium) (major-of version))
      (let ((archive (extract "cef.nix" "  archive = \"([^\"]*)\";" "archive"))
            (top (extract "cef.nix" "  top = \"([^\"]*)\";" "top")))
        (unless (and (string-contains archive "${version}")
                  (string-contains archive "${commit}")
                  (string-contains archive "${chromium}"))
          (add! "cef.nix archive ~a does not derive its name from the pins" archive))
        (unless (and (string-contains top "${version}")
                  (string-contains top "${commit}")
                  (string-contains top "${chromium}"))
          (add! "cef.nix top ~a does not derive its name from the pins" top)))
      (let ((from-base32 (nix-base32-decode (assoc-ref cef 'sha256)))
            (from-sri (base64-decode
                       (let ((hash (assoc-ref nix 'hash)))
                         (substring hash (string-length "sha256-"))))))
        (if (or (not from-base32) (not from-sri))
          (add! "the CEF SHA-256 spellings could not be decoded")
          (same! "CEF SHA-256" (bytes->hex from-base32) (bytes->hex from-sri))))

      ;; Servo copies
      (same! "Servo workspace pin" (assoc-ref servo 'constant)
             (assoc-ref servo 'cargo))
      (same! "Cargo.lock Servo pin"
             (or (lock-version "servo") "nothing")
             (assoc-ref servo 'cargo))

      ;; WebKit binding copies
      (same! "webkit6 Cargo.lock pin"
             (or (lock-version "webkit6") "nothing")
             (assoc-ref webkit 'webkit6))
      (same! "gtk4 specifications"
             (assoc-ref webkit 'gtk4-webkit)
             (assoc-ref webkit 'gtk4-chrome))
      (let ((lock (or (lock-version "gtk4") ""))
            (spec (assoc-ref webkit 'gtk4-webkit)))
        (unless (or (string=? lock spec)
                  (string-prefix? (string-append spec ".") lock))
          (add! "Cargo.lock gtk4 ~a does not match the ~a specification" lock spec)))

      (unless (null? findings)
        (for-each (lambda (finding)
                    (format (current-error-port) "engines: ~a~%" finding))
                  (reverse findings))
        (refuse "the engine pins disagree (~a finding~a)"
                (length findings)
                (if (= 1 (length findings)) "" "s")))
      (format #t (string-append
                  "engines: CEF ~a (Chromium ~a), webkit6 ~a (gtk4 ~a), "
                  "Servo ~a agree in their copies~%")
              version chromium
              (assoc-ref webkit 'webkit6)
              (assoc-ref webkit 'gtk4-webkit)
              (assoc-ref servo 'cargo))
      #t)))

;; ====== Updating every copy ======

(define (substitute-all! paths pattern replacement)
  (for-each (lambda (path) (substitute path pattern replacement)) paths))

(define (update)
  "Upgrade the three engine pins to their latest available releases."
  (let* ((cef-crate (latest-crate "cef"))
         (plus (string-index cef-crate #\+))
         (cef-crate-major (major-of (if plus (substring cef-crate 0 plus) cef-crate)))
         (runtime-pin (or (and plus (substring cef-crate (1+ plus))) #f))
         (servo-latest (latest-crate "servo"))
         (webkit-latest (latest-crate "webkit6")))
    (unless runtime-pin
      (refuse "crates.io's latest cef crate ~a names no CEF distribution" cef-crate))
    (let* ((entry (cef-index-entry runtime-pin))
           (tag (parse-cef-tag (json-ref entry "cef_version")))
           (new-version (car tag))
           (new-commit (cadr tag))
           (new-chromium (caddr tag))
           (file (cef-minimal-file entry))
           (archive (json-ref file "name"))
           (sha1 (json-ref file "sha1"))
           (url (string-append "https://cef-builds.spotifycdn.com/" archive))
           (named (getenv "ANANSI_CEF_ARCHIVE"))
           (reuse (and named (file-exists? named)))
           (path (if reuse named
                   (string-append (or (getenv "TMPDIR") "/tmp")
                                  "/anansi-cef-update-"
                                  (number->string (getpid)) ".tar.bz2"))))
      (format #t "engines: latest: cef crate ~a, CEF release ~a (Chromium ~a), webkit6 ~a, servo ~a~%"
              cef-crate new-version new-chromium webkit-latest servo-latest)
      (unless reuse
        (format #t "engines: downloading ~a~%" url)
        (run! "curl" "-fsSL" "-o" path url))
      (let* ((digest (sha256-of-file path))
             (bytes (hex->bytes digest))
             (guix-hash (nix-base32-encode bytes))
             (sri-hash (string-append "sha256-" (base64-encode bytes)))
             (old-cef (cef-pins))
             (old-version (assoc-ref old-cef 'version))
             (old-chromium (assoc-ref old-cef 'chromium))
             (old-commit (assoc-ref old-cef 'commit)))
        (unless reuse
          (when (file-exists? path) (delete-file path)))
        ;; CEF: every copy, then the old literal names in comments too.
        (substitute-all! '("cef.scm")
                         "define %cef-version \"([^\"]*)\"" new-version)
        (substitute-all! '("cef.scm")
                         "define %cef-chromium \"([^\"]*)\"" new-chromium)
        (substitute-all! '("cef.scm")
                         "define %cef-commit \"([^\"]*)\"" new-commit)
        (substitute-all! '("cef.scm")
                         "define %cef-sha256\n  \"([^\"]*)\"" guix-hash)
        (substitute-all! '("cef.scm")
                         "define %cef-sha1\n  \"([^\"]*)\"" sha1)
        (substitute-all! '("cef.nix")
                         "  version = \"([^\"]*)\";" new-version)
        (substitute-all! '("cef.nix")
                         "  chromium = \"([^\"]*)\";" new-chromium)
        (substitute-all! '("cef.nix")
                         "  commit = \"([^\"]*)\";" new-commit)
        (substitute-all! '("cef.nix")
                         "  sha1 = \"([^\"]*)\";" sha1)
        (substitute-all! '("cef.nix")
                         "    hash = \"([^\"]*)\";" sri-hash)
        (substitute-all! '("host/crates/engine-chromium-cef/src/distribution.rs")
                         "pub const PINNED_VERSION: &str = \"([^\"]*)\";" new-version)
        (substitute-all! '("host/crates/engine-chromium-cef/src/distribution.rs")
                         "pub const PINNED_CHROMIUM_VERSION: &str = \"([^\"]*)\";"
                         new-chromium)
        (substitute-all! '("host/crates/engine-chromium-cef/src/distribution.rs")
                         "pub const MINIMUM_VERSION: &str = \"([^\"]*)\";"
                         (string-append (major-of new-version) ".0.0"))
        (substitute-all! '("host/crates/engine-chromium-cef/Cargo.toml")
                         "cef = \\{ version = \"([^\"]*)\"" cef-crate-major)
        (for-each (lambda (path)
                    (replace-all path old-version new-version)
                    (replace-all path old-chromium new-chromium)
                    (replace-all path old-commit new-commit))
                  '("cef.scm" "cef.nix"
                    "host/crates/engine-chromium-cef/src/distribution.rs"))
        ;; Servo and WebKit.
        (substitute "Cargo.toml" "servo = \\{ version = \"=([^\"]*)\"" servo-latest)
        (substitute "host/crates/engine-servo/src/lib.rs"
                    "pub const SERVO_VERSION: &str = \"([^\"]*)\";"
                    servo-latest)
        (substitute "host/crates/engine-webkit/Cargo.toml"
                    "webkit6 = \\{ version = \"([^\"]*)\"" webkit-latest)
        (format #t "engines: running cargo update~%")
        (run! "sh" "-c" "cd \"$1\" && cargo update" "sh" %repo)
        (check)
        (format #t "engines: updated CEF to ~a (sha256 ~a), webkit6 to ~a and Servo to ~a~%"
                new-version digest webkit-latest servo-latest)))))

;; ====== The command line ======

(define (main arguments)
  (let ((command (if (pair? arguments) (car arguments) "check")))
    (cond
      [(string=? command "check") (check) (exit 0)]
      [(string=? command "update") (update) (exit 0)]
      [else
        (refuse "unknown command ~s (expected check or update)" command)])))

(main (cdr (command-line)))
