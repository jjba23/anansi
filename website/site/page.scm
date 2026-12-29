;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The shell every page of the site wears.
;;
;; One document head, one navigation bar, one footer, and a page written in
;; hygguile components: the stylesheet is Olive's, the tokens, the ink, the
;; frost and the theme toggle are the framework's, and the page adds only its
;; own layout.
;;
;; Every link is written relative to the page that carries it, because the site
;; is a directory of files and not a server with a root: `index.html' links to
;; `docs/design.html', and `docs/design.html' links back with `../index.html'.
;; `root-of' is the one place that decides how many `../' a page needs.
;;
;; Code:

(define-module (site page)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (hygguile hygguile)
  #:use-module (hygguile sxml)
  #:use-module (site docs)
  #:export (page
            document-page
            root-of
            site-nav
            site-footer
            source-url))

;; The project's own address, and the trunk a source link points at.
(define %home "https://github.com/jjba23/anansi")
(define %trunk "https://github.com/jjba23/anansi/blob/trunk/")

(define (source-url path)
  "PATH in the tree as a link to its source on GitHub."
  (string-append %trunk path))

;; ====== Relative links ======

(define (depth-prefix output)
  "The `../' a page at OUTPUT needs to reach the site's root."
  (let loop ((from 0)
             (out '()))
    (let ((slash (string-index output #\/ from)))
      (if slash
        (loop (+ slash 1) (cons "../" out))
        (string-concatenate (reverse out))))))

(define (root-of output)
  "A procedure that turns a site path into a link from the page at OUTPUT.

A path that leaves the site -- an address on the web -- is its own link and is
left alone, so the same procedure serves the bar, the footer and the cards."
  (let ((prefix (depth-prefix output)))
    (lambda (path)
      (if (string-contains path "://")
        path
        (string-append prefix path)))))

;; ====== The bar and the footer ======

;; The pages a reader reaches from anywhere.  The chapters have a list of their
;; own in the sidebar of a documentation page; this is the short way in.
(define %site-nav
  '(("Overview" . "index.html")
    ("Design" . "docs/design.html")
    ("Manual" . "docs/manual.html")
    ("ADRs" . "docs/adr/index.html")
    ("Readme" . "readme.html")))

(define (site-nav root current)
  "The links a page of the site carries in its bar, CURRENT being its own."
  (map (lambda (entry)
         (nav-link (car entry)
                   #:href (root (cdr entry))
                   #:active (and current (string=? current (cdr entry)))))
       %site-nav))

(define (brand-node root)
  "The site's mark, at the head of the bar."
  `(a (@ (href ,(root "index.html"))
         (class ,(mk-class '(no-underline
                             flex
                             flex-row
                             items-center
                             gap-2))))
      (img (@ (src ,(root "resources/anansi-squircle-small.png"))
              (alt "")
              (class ,(mk-class '(h-8 w-8 rounded-lg shadow-md))))
           "")
      (span (@ (class ,(mk-class '(hg-gradient-text
                                   text-xl
                                   font-bold
                                   font-sans))))
            "anansi")))

(define (site-header root current)
  "The frosted bar every page carries: the brand, the sections, the theme toggle.

The markup is the page's own rather than the framework's plain navbar because
the site needs one layout on a phone (brand and theme toggle on top, links
underneath) and another on a wide screen (brand left, links centred, theme
toggle right).  `website/site.css' holds those two layouts; the markup keeps
the framework's link components and utilities."
  `(header (@ (class ,(mk-class '(hg-site-header
                                  bg-stone-300/75
                                  dark:bg-onyx-700/75
                                  hg-frost
                                  shadow-md
                                  sticky
                                  top-0
                                  w-full
                                  z-32))))
           (div (@ (class ,(mk-class '(hg-site-header-inner
                                       mx-auto
                                       max-w-360
                                       w-full
                                       px-4 sm:px-6 lg:px-8))))
                (div (@ (class "hg-site-brand"))
                     ,(brand-node root))
                (nav (@ (class "hg-site-nav")
                        (aria-label "Site"))
                     ,@(site-nav root current))
                ,@(ui-mode-button #:content "Light / dark"))))

(define (site-footer root)
  "The footer every page of the site ends with."
  (footer
   `((div (@ (class ,(mk-class '(mx-auto
                                 max-w-360
                                 w-full
                                 flex
                                 flex-col
                                 gap-3))))
          (div (@ (class ,(mk-class '(flex flex-col gap-2))))
               ,(p (string-append "anansi — the infinitely extensible web browser: "
                                  "a live Lisp program with a Guile Scheme core and "
                                  "a Rust GTK host.")
                   #:size '(text-md)
                   #:weight '(font-medium))
               (div (@ (class ,(mk-class '(flex flex-row flex-wrap gap-x-4 gap-y-2
                                                items-center))))
                    ,@(map (lambda (entry)
                             (a (car entry)
                                #:href (root (cdr entry))
                                #:size '(text-md)))
                           '(("source" . "https://github.com/jjba23/anansi")
                             ("decision records" . "docs/adr/index.html")
                             ("the manual" . "docs/manual.html")
                             ("the licence" . "LICENSE")))))
          (div (@ (class ,(mk-class '(flex flex-col gap-1))))
               ,(p (list "Built with "
                         (a "hygguile"
                            #:href "https://github.com/jjba23/hygguile"
                            #:size '(text-md))
                         " and "
                         (a "Olive CSS"
                            #:href "https://github.com/jjba23/olive-css"
                            #:size '(text-md))
                         " from S-expressions, published from the tree's own Markdown.")
                   #:size '(text-md)
                   #:weight '(font-light))
               ,(p "MIT, © 2026 Josep Bigorra"
                   #:size '(text-md)
                   #:weight '(font-light)))))))

;; ====== The document head ======

(define* (page-head #:key title description root image)
  "The head every page carries: the title, the description a link preview
reads, the framework's own meta and resources, and the stylesheet."
  `((title ,title)
    ,(hygguile-recommended-meta)
    ,@(if description
        `((meta (@ (name "description")
                   (content ,description))
                ""))
        '())
    (meta (@ (property "og:title")
             (content ,title))
          "")
    (meta (@ (property "og:site_name")
             (content "anansi"))
          "")
    (meta (@ (property "og:type")
             (content "website"))
          "")
    ,@(if description
        `((meta (@ (property "og:description")
                   (content ,description))
                ""))
        '())
    ,@(if image
        `((meta (@ (property "og:image")
                   (content ,image))
                "")
          (meta (@ (name "twitter:card")
                   (content "summary_large_image"))
                ""))
        '())
    ,(hygguile-recommended-resources)
    ;; Olive is the one stylesheet the site ships as a file of its own: it is
    ;; large enough to cache and the framework inlines everything else.
    (link (@ (rel "stylesheet")
             (href ,(root "olive.min.css")))
          "")))

;; ====== The shell ======

(define* (page #:key
               title
               (description #f)
               (image "resources/anansi-squircle-small.png")
               output
               (current #f)
               body)
  "The HTML of one page of the site: TITLE in the head, BODY inside the shell.

OUTPUT is the path the page lands on and is what every relative link is written
from; CURRENT marks the link of the page itself in the bar."
  (let ((root (root-of output)))
    (with-output-to-string
      (lambda ()
        (sxml->xml
         `(,doctype-html
           (html (@ (lang "en")
                    (class ,(mk-class '(scroll-smooth))))
                 (head ,@(page-head #:title title
                                    #:description description
                                    #:root root
                                    #:image (and image (root image))))
                 (body (@ (class ,(mk-class '(bg-stone-100
                                              dark:bg-onyx-900
                                              font-sans
                                              min-h-screen
                                              text-onyx-500
                                              dark:text-stone-300))))
                       ,notification-tray
                       ,(site-header root current)
                       ,@body
                       ,(site-footer root)))))))))

;; ====== A documentation page ======

(define (chapter-section documents root)
  "The sidebar's chapters, each pointing at its own page."
  (cons "The chapters"
        (map (lambda (document)
               (cons (document-title document)
                     (root (document-output document))))
             (filter (lambda (document)
                       (eq? 'chapter (document-kind document)))
                     documents))))

(define (record-section documents root)
  "The sidebar's way into the decision records."
  (cons "The records"
        (list (cons (format #f "the index (~a records)"
                            (length (filter (lambda (document)
                                              (eq? 'adr (document-kind document)))
                                            documents)))
                    (root "docs/adr/index.html"))
              (cons "the readme" (root "readme.html")))))

(define (documentation-sections documents root)
  "The sections both the desktop sidebar and the phone menu carry."
  (list (chapter-section documents root)
        (record-section documents root)))

(define %disclosure-summary-classes
  '(flex
    flex-row
    items-center
    justify-between
    gap-2
    cursor-pointer
    select-none
    rounded-2xl
    border-2
    border-stone-500/25
    dark:border-onyx-100/25
    bg-stone-100/75
    dark:bg-onyx-900/50
    px-4 py-3
    font-sans font-medium
    text-onyx-500
    dark:text-stone-300
    focus-visible:outline-2
    focus-visible:outline-offset-2
    outline-onyx-500))

(define (documentation-menu documents root current)
  "The collapsible documentation list a narrow screen gets.

The sidebar becomes a plain list above the article below the large breakpoint,
which on a long manual pushes the page a thousand pixels down.  A native
`<details>' keeps the menu one tap away without JavaScript, and the desktop
sidebar beside it stays the full sticky list from the large breakpoint up."
  `(details (@ (class "hg-docs-menu"))
            (summary (@ (class ,(mk-class %disclosure-summary-classes)))
                     (span (@ (class ,(mk-class '(flex flex-row items-center gap-2))))
                           ,(icon #:type 'list
                                  #:weight 'bold
                                  #:icon-css '(text-xl))
                           "Documentation menu")
                     ,(icon #:type 'caret-down
                            #:weight 'bold
                            #:icon-css '(hg-docs-menu-caret text-lg)))
            (div (@ (class "hg-docs-menu-panel"))
                 ,@(sidebar #:sections (documentation-sections documents root)
                            #:current current
                            #:sticky? #f
                            #:label "The documentation and records"))))

(define (page-toc-rows document)
  "The section rows of DOCUMENT, or the empty list when it has no rail.

Only a chapter has one: a decision record is short enough to read, and the index
over them is a table already.  A chapter with fewer than three sections has no
rail either, and neither has one with more than forty -- a list that long is a
second table of contents rather than a way across the page."
  (let* ((outline (document-outline document))
         (rows (if (null? outline)
                 '()
                 (let ((level (apply min (map car outline))))
                   (filter (lambda (row) (= (car row) level)) outline)))))
    (if (or (not (eq? 'chapter (document-kind document)))
          (< (length rows) 3)
          (> (length rows) 40))
      '()
      rows)))

(define (page-toc-list rows)
  "The links of the section list ROWS carry."
  `(ul (@ (class ,(mk-class '(flex flex-col gap-1
                                   list-none p-0
                                   text-md))))
       ,@(map (lambda (row)
                `(li (@ (class ,(mk-class '(pl-1))))
                     ,(a (cadr row)
                         #:href (string-append "#" (caddr row))
                         #:size '(text-md)
                         #:weight '(font-normal))))
              rows)))

(define (page-toc document)
  "The rail of the sections DOCUMENT is divided into, or nothing.

A wide screen gets the open rail beside the prose, the way it was; a phone gets
the same links behind an `On this page' disclosure so the article starts near
the top of the screen.  `website/site.css' shows one and hides the other."
  (let ((rows (page-toc-rows document)))
    (if (null? rows)
      '()
      (list
       `(nav (@ (aria-label "On this page")
                (class ,(mk-class '(hg-docs-toc-desktop
                                    flex flex-col gap-2
                                    rounded-2xl
                                    border-2
                                    border-stone-500/25
                                    dark:border-onyx-100/25
                                    bg-stone-100/75
                                    dark:bg-onyx-900/50
                                    p-4
                                    my-6))))
             ,(p "On this page"
                 #:size '(text-sm)
                 #:weight '(font-bold))
             ,(page-toc-list rows))
       `(details (@ (class "hg-docs-toc-mobile"))
                 (summary (@ (class ,(mk-class %disclosure-summary-classes)))
                          (span (@ (class ,(mk-class '(flex flex-row items-center gap-2))))
                                ,(icon #:type 'list
                                       #:weight 'bold
                                       #:icon-css '(text-xl))
                                "On this page")
                          ,(icon #:type 'caret-down
                                 #:weight 'bold
                                 #:icon-css '(hg-docs-menu-caret text-lg)))
                 (div (@ (class "hg-docs-toc-panel"))
                      (nav (@ (aria-label "On this page")
                              (class ,(mk-class '(flex flex-col gap-2
                                                       rounded-2xl
                                                       border-2
                                                       border-stone-500/25
                                                       dark:border-onyx-100/25
                                                       bg-stone-100/75
                                                       dark:bg-onyx-900/50
                                                       p-4))))
                           ,(page-toc-list rows))))))))

(define (kind-badge kind)
  "The badge that says what sort of page this is."
  (case kind
    [(adr) (badge "decision record" #:variant 'info)]
    [(adr-index) (badge "index" #:variant 'info)]
    [(readme) (badge "readme" #:variant 'neutral)]
    [else (badge "chapter" #:variant 'neutral)]))

(define* (document-page document documents)
  "The page DOCUMENT is published as, with the chapters beside it.

DOCUMENTS is the whole corpus, which is what the sidebar lists."
  (let* ((output (document-output document))
         (root (root-of output))
         (title (document-title document)))
    (page #:title (string-append title " — anansi")
          #:description (document-blurb document)
          #:output output
          ;; a record's place in the bar is the index over the records, since
          ;; the bar has no room for a hundred and one of them
          #:current (if (eq? 'adr (document-kind document))
                      "docs/adr/index.html"
                      output)
          #:body
          `((div (@ (class ,(mk-class '(mx-auto
                                        max-w-360
                                        w-full
                                        px-4 sm:px-6 lg:px-8
                                        py-8
                                        flex flex-col lg:flex-row
                                        gap-8))))
                 ,(documentation-menu documents root (root output))
                 (div (@ (class "hg-docs-sidebar"))
                      ,@(sidebar #:sections (documentation-sections documents root)
                                 #:current (root output)
                                 #:label "The documentation"))
                 (article (@ (class ,(mk-class '(hg-doc-body
                                                 flex-1
                                                 min-w-0
                                                 max-w-4xl
                                                 flex flex-col))))
                          (header (@ (class ,(mk-class '(flex flex-col
                                                              gap-2
                                                              pb-4
                                                              border-b-2
                                                              border-stone-500/25
                                                              dark:border-onyx-100/25))))
                                  (div (@ (class ,(mk-class '(flex flex-row
                                                                   flex-wrap
                                                                   items-center
                                                                   gap-3))))
                                       ,(kind-badge (document-kind document))
                                       ,(a "source on GitHub"
                                           #:href (source-url (document-source document))
                                           #:size '(text-md)
                                           #:weight '(font-normal)))
                                  ,(h1 title
                                       #:size '(text-3xl sm:text-4xl)
                                       #:color '(hg-gradient-text))
                                  ,(p (document-blurb document)
                                      #:weight '(font-light)))
                          ,@(page-toc document)
                          ,@(document-body document)
                          (footer (@ (class ,(mk-class '(pt-8
                                                         mt-8
                                                         border-t-2
                                                         border-stone-500/25
                                                         dark:border-onyx-100/25))))
                                  (div (@ (class ,(mk-class '(flex flex-row
                                                                   flex-wrap
                                                                   gap-4
                                                                   items-center))))
                                       ,(a "back to the overview"
                                           #:href (root "index.html"))
                                       ,(a "all the chapters"
                                           #:href (root "docs/design.html"))
                                       ,(a "the records"
                                           #:href (root "docs/adr/index.html"))))))))))
