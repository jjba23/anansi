;; anansi -- the modes this tree ships
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The list of mode files a program installs (M3-08).
;;
;; This module exists so that the *program* decides which modes are loaded and the
;; session does not: `make-session' starts with an empty registry, so a test's
;; registry holds exactly what the test put in it, and `main' installs this list
;; before the configuration's `modes' row is enabled.
;;
;; It is one list of name/installer pairs, and it is the only thing a shipped mode
;; touches outside its own file.  Adding a mode is: write the file, export its
;; installer, add one line here.  Nothing in `(anansi session)', `(anansi mode)' or
;; `(anansi policy)' knows the name of a shipped mode, which is what makes the modes
;; prove the API rather than be a special case of it -- and why a third party's mode
;; file needs no entry anywhere: whoever starts the browser installs it too.
;;
;; Nothing here reads a file, starts a process or names an OS (invariant 12).

(define-module (anansi modes)
  #:declarative? #t
  #:use-module (anansi modes adblock)
  #:use-module (anansi modes blocklist)
  #:use-module (anansi modes clean-urls)
  #:use-module (anansi modes cookie-banner)
  #:use-module (anansi modes dark)
  #:use-module (anansi modes force-https)
  #:use-module (anansi modes grayscale)
  #:use-module (anansi modes high-contrast)
  #:use-module (anansi modes no-autoplay)
  #:use-module (anansi modes no-image)
  #:use-module (anansi modes no-motion)
  #:use-module (anansi modes no-script)
  #:use-module (anansi modes no-webgl)
  #:use-module (anansi modes reader)
  #:use-module (anansi modes small-web)
  #:use-module (anansi modes user-css)
  #:use-module (anansi modes zoom)
  #:export (shipped-modes
            shipped-mode-names
            install-shipped-modes!))

;; The pairs, in install order.  The order is the order the modes are *defined*,
;; not the order they compose in: composition reads priority (M3-01), so two modes
;; here never depend on being listed before each other.
(define shipped-modes
  (list (cons 'adblock define-adblock-mode!)
        (cons 'blocklist define-blocklist-mode!)
        (cons 'clean-urls define-clean-urls-mode!)
        (cons 'cookie-banner define-cookie-banner-mode!)
        (cons 'dark define-dark-mode!)
        (cons 'force-https define-force-https-mode!)
        (cons 'grayscale define-grayscale-mode!)
        (cons 'high-contrast define-high-contrast-mode!)
        (cons 'no-autoplay define-no-autoplay-mode!)
        (cons 'no-image define-no-image-mode!)
        (cons 'no-motion define-no-motion-mode!)
        (cons 'no-script define-no-script-mode!)
        (cons 'no-webgl define-no-webgl-mode!)
        (cons 'reader define-reader-mode!)
        (cons 'small-web define-small-web-mode!)
        (cons 'user-css define-user-css-mode!)
        (cons 'zoom define-zoom-mode!)))

(define (shipped-mode-names)
  "Return the names of the modes this tree ships, as symbols, in install order."
  (map car shipped-modes))

(define (install-shipped-modes! session)
  "Define every mode this tree ships in @var{session}, and return @var{session}.

This is what the core's program passes as `make-session''s `#:install-modes'.  Each
installer defines its mode, its commands and its hooks; the modes are *not* enabled
here, because enabling is the configuration's row or the user's command, and a
browser that turned every shipped mode on by itself would be a browser doing work
nobody asked for."
  (for-each (lambda (entry) ((cdr entry) session)) shipped-modes)
  session)
