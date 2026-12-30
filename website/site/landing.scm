;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The landing page: the one page of the site that is written rather than
;; rendered from a document.
;;
;; It is built from the same components as the chapters -- the glass hero and
;; its drifting washes, the cards, the badges, the figures, the stat blocks --
;; so the front page and the documentation behind it are one design.  What it
;; says about the project is read from the tree where it can be: the version
;; out of `Cargo.toml', the chapters and the decision records out of the corpus
;; the rest of the site renders, so a card that names a chapter links at the
;; page that chapter is.
;;
;; Code:

(define-module (site landing)
  #:declarative? #t
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (hygguile hygguile)
  #:use-module (site docs)
  #:use-module (site markdown)
  #:use-module (site page)
  #:export (landing-page))

;; ====== What the tree says about itself ======

(define (anansi-version)
  "The version `Cargo.toml' declares for the workspace.

The version is the workspace package's line, not a line at the start of the
file -- the workspace manifest opens with comments, so an anchored regexp
never saw it and the page quietly fell back to the current tree."
  (let ((lines (string-split (call-with-input-file "Cargo.toml"
                                                   (lambda (port) (get-string-all port)))
                             #\newline)))
    (let loop ((lines lines))
      (cond
        [(null? lines) "the current tree"]
        [(string-prefix? "version = \"" (car lines))
         (let* ((prefix "version = \"")
                (rest (substring (car lines) (string-length prefix)))
                (end (or (string-index rest #\") (string-length rest))))
           (substring rest 0 end))]
        [else (loop (cdr lines))]))))

(define (chapters documents)
  "The chapters of the documentation, in reading order."
  (filter (lambda (document) (eq? 'chapter (document-kind document)))
          documents))

(define (records documents)
  "The decision records, in number order."
  (filter (lambda (document) (eq? 'adr (document-kind document)))
          documents))

;; ====== The marks of the projects anansi stands on ======

;; The badges README.md carries, and the address each one is a link to.  A badge
;; is a claim about a dependency, so the badge and its link are written once,
;; here, and both the front page and the readme's own page can show them.
(define %badges
  '(("rust-edition-2024.svg" . "https://www.rust-lang.org/")
    ("gtk4.svg" . "https://docs.gtk.org/gtk4/")
    ("scheme-guile.svg" . "https://www.gnu.org/software/guile/")
    ("gnu-guix.svg" . "https://guix.gnu.org/")
    ("nix-flake.svg" . "https://nixos.org/")
    ("maak.svg" . "https://github.com/jjba23/maak")
    ("i18n-gnu-gettext.svg" . "https://www.gnu.org/software/gettext/")
    ("license-mit.svg" . "LICENSE")
    ("jointhefreeworld-org.svg" . "https://jointhefreeworld.org/")))

(define (badges root)
  "The badges, each a link to what it names."
  (map (lambda (badge)
         `(a (@ (href ,(root (cdr badge))))
             ,(img #:src (root (string-append "resources/badges/"
                                              (car badge)))
                   #:alt (car badge)
                   #:img-classes '(h-5 w-auto)
                   #:rounding '()
                   #:shadow '())))
       %badges))

;; ====== Pieces ======

;; The card surface the landing page uses everywhere.  Hygguile's `card' takes
;; a class list that replaces its default, so a card that only passed `h-full'
;; lost its surface; naming the whole surface here gives every card the same
;; border, frost, height and no stray vertical margin inside a grid.
(define %card-classes
  '(bg-stone-300/75
    dark:bg-onyx-700/75
    rounded-xl
    shadow-md
    border-2
    border-stone-500/50
    dark:border-onyx-100/50
    overflow-hidden
    flex
    flex-col
    h-full))

;; A run of shell a reader can copy: the preformatted block the chapters already
;; use, with the commands escaped for it.
(define (snippet text)
  (pre (escape-html text)
       #:size '(text-sm)
       #:leading '(leading-5)))

;; A button that is a link.  The framework's buttons are `<button>' elements
;; with an `onclick', and a page whose way in needs a script to work is not the
;; page this browser is about: these are anchors that look like buttons, so the
;; front door works with JavaScript switched off.
(define* (cta label href #:key (primary? #f))
  "The link LABEL, dressed as the page's main action or its second."
  `(a (@ (href ,href)
         (class ,(mk-class
                  (if primary?
                    '(no-underline
                      rounded-lg
                      px-5 py-2
                      font-sans text-md font-medium
                      bg-stone-300 dark:bg-onyx-700
                      text-onyx-500 dark:text-stone-300
                      border-2
                      border-stone-500/50 dark:border-onyx-100/50
                      hover:bg-stone-400 dark:hover:bg-onyx-500
                      transition-colors duration-150
                      focus-visible:outline-2
                      focus-visible:outline-offset-2
                      outline-onyx-500)
                    '(no-underline
                      rounded-lg
                      px-5 py-2
                      font-sans text-md font-normal
                      hg-frost hg-frost-pill
                      bg-stone-100/50 dark:bg-onyx-900/50
                      text-onyx-500 dark:text-stone-300
                      border-2
                      border-stone-500/25 dark:border-onyx-100/25
                      hover:bg-stone-100/90 dark:hover:bg-onyx-900/75
                      transition-colors duration-150
                      focus-visible:outline-2
                      focus-visible:outline-offset-2
                      outline-onyx-500)))))
      ,label))

(define (feature-card icon-name title description)
  "One card of the grid of what the browser does."
  (card
   (card-body
    `((div (@ (class ,(mk-class '(flex flex-row items-center gap-3))))
           ,(icon #:type icon-name
                  #:weight 'bold
                  #:icon-css '(text-2xl
                               text-jeans-blue-500
                               dark:text-moonstone-300))
           ,(card-title title))
      ,(p description
          #:size '(text-md)
          #:weight '(font-light))))
   #:card-classes %card-classes))

(define (stat value label)
  "One figure of the row under the hero."
  (stat-card #:value value
             #:label label))

(define (chapter-card document root)
  "The card that names a chapter of the documentation."
  (card
   (card-body
    `((div (@ (class ,(mk-class '(flex flex-row items-center
                                       justify-between gap-2))))
           ,(card-title (document-title document))
           ,(icon #:type 'arrow-up-right
                  #:weight 'regular
                  #:icon-css '(text-xl
                               text-onyx-300
                               dark:text-stone-500)))
      ,(p (document-blurb document)
          #:size '(text-md)
          #:weight '(font-light))))
   #:card-classes %card-classes))

(define (chapter-link document root)
  "A chapter's card, as one link a reader can click anywhere on."
  `(a (@ (href ,(root (document-output document)))
         (class ,(mk-class '(no-underline
                             block
                             h-full
                             transition-transform
                             duration-150
                             hover:scale-105
                             focus-visible:outline-2
                             focus-visible:outline-offset-2
                             outline-onyx-500))))
      ,(chapter-card document root)))

;; ====== The sections ======

(define (hero documents root)
  "The plate on the front door: the mark, the name and the three ways in."
  (glass-panel
   `((div (@ (id "top")
             (class ,(mk-class '(flex flex-col items-start gap-3))))
          ,(img #:src (root "resources/anansi-squircle-small.png")
                #:alt "anansi's mark"
                #:loading 'eager
                #:fetch-priority "high"
                #:img-classes '(h-16 w-16)
                #:rounding '(rounded-2xl))
          ,(h1 "anansi"
               #:color '(hg-gradient-text)
               #:size '(text-4xl sm:text-6xl))
          ,(sub-h2 "the infinitely extensible web browser"
                   #:size '(text-xl sm:text-2xl)))
     (div (@ (class ,(mk-class '(flex flex-row flex-wrap gap-3
                                      items-center))))
          ,(cta "read the manual" (root "docs/manual.html") #:primary? #t)
          ,(cta "the design" (root "docs/design.html"))
          ,(cta "source on GitHub" "https://github.com/jjba23/anansi"))
     (div (@ (class ,(mk-class '(max-w-prose flex flex-col gap-4))))
          ,(p (list "anansi is a web browser that is a live Lisp program: a "
                    (strong "Guile Scheme core")
                    " owns tabs, splits, keys, history, bookmarks, passwords, "
                    "proxy contexts and modes, and a "
                    (strong "Rust GTK host")
                    " owns the window, the engine and the socket between them.")
              #:weight '(font-light))
          ,(p (list "Real engines render the page — Chromium through CEF, and "
                    "WebKitGTK as the second — and one contract hides the "
                    "difference. Everything else is yours: the core reloads "
                    "from source while the window stays up, so you change how "
                    "the browser behaves by editing a file, not by clicking "
                    "through a settings page.")
              #:weight '(font-light))
          (div (@ (class ,(mk-class '(flex flex-row flex-wrap gap-2
                                           items-center))))
               ,@(badges root))))
   #:content-classes '(flex flex-col gap-8)
   #:washes (list (glass-wash '(bg-naples-yellow-500/75 w-96 h-96 left-4 top-4)
                              #:delay -6)
                  (glass-wash '(bg-china-rose-500/50 w-72 h-72 right-4 top-4)
                              #:delay -14)
                  (glass-wash '(bg-jeans-blue-500/50 w-96 h-96 right-24
                                                     bottom-4)
                              #:delay -22)
                  (glass-wash '(bg-asparagus-500/50 w-72 h-72 left-4 bottom-4)
                              #:delay -9))
   #:drift? #t
   #:accent (linear-gradient '()
                             #:container-class (mk-class '(absolute top-0
                                                                    left-0 h-1 w-full
                                                                    opacity-90))
                             #:direction 'right
                             #:steps '("oklch(0.7404 0.1399 91.55 / 1)"
                                       "oklch(0.6183 0.1557 45.26 / 1)"
                                       "oklch(0.4929 0.161 279.98 / 1)"
                                       "oklch(0.6609 0.0708 213.97 / 1)"))))

(define (figures documents root)
  "The numbers a reader can check: the chapters, the records, the engines."
  `(div (@ (class ,(mk-class '(grid grid-cols-2 lg:grid-cols-4 gap-4 my-8))))
        ,(stat (number->string (length (chapters documents)))
               "chapters of documentation")
        ,(stat (number->string (length (records documents)))
               "decision records, one file each")
        ,(stat "2" "real engines behind one contract")
        ,(stat (anansi-version) "the last tag")))

(define (film root)
  "The film: what the window does, in motion."
  `(section (@ (id "film")
               (class ,(mk-class '(my-16 flex flex-col gap-4))))
            ,(h2 "the browser, in motion" #:color '(hg-gradient-text))
            ,(p (list "Two real engines, a Lisp core that reloads from "
                      "source, and a window whose mode line is the core's.")
                #:weight '(font-light))
            ,(figure
              `(a (@ (href ,(root "resources/anansi-demo.mp4"))
                     (title "the long film, 77 s"))
                  ,(img #:src (root "resources/anansi-demo.gif")
                        #:alt (string-append
                               "anansi's window: tabs, the which-key panel, "
                               "the prompt, and the core reloading from source")
                        #:loading 'eager
                        #:rounding '(rounded-2xl)))
              #:caption (list "the short film (36 s) — "
                              (a "the long one" #:href (root "resources/anansi-demo.mp4"))
                              " is 77 s, and "
                              (a "the manual"
                                 #:href (root "docs/manual.html"))
                              " carries a clip of every feature"))
            (div (@ (class ,(mk-class '(flex flex-row flex-wrap gap-3))))
                 ,(a "the short film" #:href (root "resources/anansi-demo.gif"))
                 ,(a "the long film (MP4)" #:href (root "resources/anansi-demo.mp4"))
                 ,(a "the manual, with clips" #:href (root "docs/manual.html")))))

(define (features)
  "The grid of what the browser does today."
  `(section (@ (id "what-it-does")
               (class ,(mk-class '(my-16 flex flex-col gap-4))))
            ,(h2 "what it does" #:color '(hg-gradient-text))
            ,(p (list "Every command is reachable from " (kbd "M-x") ", every "
                      "command has a docstring, and a maskable key map with a "
                      "which-key panel sits under it all.")
                #:weight '(font-light))
            (div (@ (class ,(mk-class '(grid grid-cols-1
                                             md:grid-cols-2
                                             gap-5
                                             my-6
                                             items-stretch))))
                 ,(feature-card 'globe
                                "Real engines, one contract"
                                (string-append
                                 "Chromium through CEF and WebKitGTK as the "
                                 "supported two, Servo behind an opt-in flag. No "
                                 "HTML parser, no CSS engine, no compositor of "
                                 "our own, and no policy that branches on which "
                                 "engine is drawing."))
                 ,(feature-card 'keyboard
                                "The keyboard comes first"
                                (string-append
                                 "Emacs-style keys by default, M-x with "
                                 "completion, a which-key panel under a held "
                                 "prefix, hints read off the page, the page's "
                                 "own outline, and describe- commands that answer "
                                 "from the live browser."))
                 ,(feature-card 'code
                                "Hack it while it runs"
                                (string-append
                                 "Modes are the extension system — Guile files for "
                                 "adblock, reader, small-web, user-css, blocklist, "
                                 "dark, force-HTTPS and zoom — and the core reloads "
                                 "from source without the window disappearing."))
                 ,(feature-card 'app-window
                                "A real window"
                                (string-append
                                 "GTK 4 chrome: the tab strip, the mode line, "
                                 "the echo area, the prompt. What the window "
                                 "shows is the core's: the stylesheet is its "
                                 "faces, and the window's title comes from "
                                 "the core."))
                 ,(feature-card 'plugs
                                "Yours from Emacs"
                                (string-append
                                 "An opt-in editor client endpoint projects "
                                 "the session into Emacs: a session buffer, "
                                 "completing-read over the live registry, and "
                                 "Org links."))
                 ,(feature-card 'shield-check
                                "Yours to audit"
                                (string-append
                                 "Per-view proxy contexts over Tor, "
                                 "pass, KeePassXC and 1Password-backed "
                                 "password fill, per-site "
                                 "permissions, content rules and a site crawl "
                                 "into an outline and a sitemap. MIT, in the "
                                 "open.")))))

(define (quickstart root)
  "The two commands that take a reader from nothing to a window."
  `(section (@ (id "quickstart")
               (class ,(mk-class '(my-16 flex flex-col gap-4))))
            ,(h2 "five minutes to a window" #:color '(hg-gradient-text))
            ,(p (list "Every task runs from the tree's own " (code "maak")
                      " file, in a shell the manifest describes.")
                #:weight '(font-light))
            (div (@ (class ,(mk-class '(grid grid-cols-1
                                             lg:grid-cols-2
                                             gap-5
                                             items-stretch))))
                 ,(card
                   (card-body
                    `((div (@ (class ,(mk-class '(flex flex-col gap-2))))
                           ,(card-title "install it")
                           ,(snippet
                             (string-append
                              "git clone https://github.com/jjba23/anansi\n"
                              "cd anansi\n\n"
                              "# Guix\n"
                              "guix time-machine --channels=channels.scm -- "
                              "install -f guix.scm\n\n"
                              "# Nix\n"
                              "nix build .#anansi\n\n"
                              "# or from a checkout, into $HOME/.local\n"
                              "maak install")))))
                   #:card-classes %card-classes)
                 ,(card
                   (card-body
                    `((div (@ (class ,(mk-class '(flex flex-col gap-2))))
                           ,(card-title "run it")
                           ,(snippet
                             (string-append
                              "maak demo          # the whole pipeline, no browser\n"
                              "maak window        # the real window, real Chromium\n\n"
                              "ANANSI_ENGINE=webkit maak window\n"
                              "                   # the same window, on WebKitGTK")))))
                   #:card-classes %card-classes))
            ,(p (list "The "
                      (a "manual" #:href (root "docs/manual.html"))
                      " has the key schemes, the modes, the commands and the "
                      "troubleshooting; "
                      (a "the hacking guide" #:href (root "docs/hacking.html"))
                      " says how to take a task and what the gate refuses.")
                #:weight '(font-light))))

(define (documentation documents root)
  "The map of the documentation: every chapter, and the records behind it."
  `(section (@ (id "documentation")
               (class ,(mk-class '(my-16 flex flex-col gap-4))))
            ,(h2 "the documentation" #:color '(hg-gradient-text))
            ,(p (list "Every chapter of "
                      (code "docs/")
                      ", and every decision record, published from the tree "
                      "itself: what a reader opens here is the file the "
                      "repository carries.")
                #:weight '(font-light))
            (div (@ (class ,(mk-class '(grid grid-cols-1
                                             md:grid-cols-2
                                             lg:grid-cols-3
                                             gap-5
                                             my-6
                                             items-stretch))))
                 ,@(map (lambda (document)
                          (chapter-link document root))
                        (chapters documents))
                 ,(chapter-link
                   (car (filter (lambda (document)
                                  (eq? 'adr-index (document-kind document)))
                                documents))
                   root))))

;; ====== The page ======

(define* (landing-page documents)
  "The HTML of the site's front page."
  (let ((root (root-of "index.html")))
    (page #:title "anansi — the infinitely extensible web browser"
          #:description (string-append
                         "anansi is a web browser that is a live Lisp program: "
                         "a Guile Scheme core, a Rust GTK host, and real "
                         "engines behind one contract.")
          #:output "index.html"
          #:current "index.html"
          #:body
          `((main (@ (id "content")
                     (class ,(mk-class '(mx-auto
                                         max-w-360
                                         w-full
                                         px-4 sm:px-6 lg:px-8
                                         pt-8 pb-16
                                         flex flex-col))))
                  ,(hero documents root)
                  ,(figures documents root)
                  ,(film root)
                  ,(features)
                  ,(quickstart root)
                  ,(documentation documents root)
                  ,(alert #:title (string-append "anansi is experimental, and "
                                                 (anansi-version)
                                                 " is the last tag")
                          #:body (string-append
                                  "Two real engines behind one contract, a core "
                                  "that reloads from source and a Rust host that "
                                  "owns the platform. The roadmap says what is "
                                  "next; the release notes say what each tag "
                                  "added.")
                          #:variant 'info))))))
