;; anansi -- the reader mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page that hides its article behind navigation, sidebars and banners is hard to
;; read, and stripping it down is the one page change that needs both a sheet and a
;; look at the document (M6-05).
;;
;; The mode compiles two content rules.  The script finds an article-like element,
;; counts the text it carries, and marks the root with `data-anansi-reader' as either
;; `on' or `refused'; the sheet is scoped by that attribute, so a page with no article
;; keeps its own design and shows a small refusal instead of a blank page.  Nothing
;; replaces the DOM: disabling the mode removes the sheet and the page is as it was.
;;
;; The script runs after the document has finished, which is the only time the host
;; injects content.  It is a value in a rule, not a procedure the engine calls, and it
;; reaches no network: the reader changes how a page looks, never what it is.

(define-module (anansi modes reader)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (reader-rules
            define-reader-mode!))

;; How much text an article needs before the reader takes over.  A news page carries
;; thousands of characters; a gallery caption or a login form carries far fewer, and
;; those pages are better left alone.
(define %minimum-characters 400)

;; The sheet, scoped to a root the script marked `on'.  It keeps the article's own
;; markup and only changes the measure, the type and the surrounding chrome.  The
;; `refused' state is visible on purpose: a mode that silently did nothing would look
;; like a broken key.
(define %sheet
  (string-append
   "html[data-anansi-reader=\"on\"] { background: #f7f3ea !important;"
   " color: #1f1f1f !important; }\n"
   "html[data-anansi-reader=\"on\"] body { max-width: 42rem !important;"
   " margin: 2rem auto !important; padding: 0 1.25rem !important;"
   " font: 19px/1.65 Georgia, \"Times New Roman\", serif !important; }\n"
   "html[data-anansi-reader=\"on\"] body > nav,"
   " html[data-anansi-reader=\"on\"] body > header,"
   " html[data-anansi-reader=\"on\"] body > footer,"
   " html[data-anansi-reader=\"on\"] body > aside,"
   " html[data-anansi-reader=\"on\"] body > form { display: none !important; }\n"
   "html[data-anansi-reader=\"on\"] article,"
   " html[data-anansi-reader=\"on\"] main { font-size: inherit !important; }\n"
   "html[data-anansi-reader=\"on\"] img,"
   " html[data-anansi-reader=\"on\"] video,"
   " html[data-anansi-reader=\"on\"] svg { max-width: 100% !important;"
   " height: auto !important; }\n"
   "html[data-anansi-reader=\"on\"] a { color: #8a3b12 !important; }\n"
   "html[data-anansi-reader=\"refused\"]::after { content: \"Reader mode:"
   " no readable article on this page.\"; position: fixed; right: 1rem;"
   " bottom: 1rem; padding: .4rem .7rem; border: 1px solid #8a3b12;"
   " background: #f7f3ea; color: #1f1f1f; font: 13px/1.4 sans-serif; }\n"))

;; The script that chooses between `on' and `refused'.  It reads `innerText', so a
;; hidden menu does not count as article text, and it sets the attribute instead of
;; appending anything, so running it twice is harmless.  A page that renders its
;; article after the load is watched: a mutation observer runs the same choice when
;; the body changes, which is what makes reader mode work on a single-page app without
;; a core event or a second policy bundle.
(define %script
  (string-append
   "(function(){"
   "var root=document.documentElement;"
   "function choose(){"
   "var article=document.querySelector('article, main, [role=\"main\"]');"
   "var text=article&&article.innerText?article.innerText:'';"
   "var readable=text.replace(/\\s+/g,' ').trim().length>="
   (number->string %minimum-characters)
   ";"
   "root.setAttribute('data-anansi-reader', readable?'on':'refused');"
   "return readable;"
   "}"
   "choose();"
   "if(document.body&&!window.__anansiReaderWatch){"
   "window.__anansiReaderWatch=new MutationObserver(choose);"
   "window.__anansiReaderWatch.observe(document.body,{"
   "childList:true,subtree:true,characterData:true});"
   "}"
   "return root.getAttribute('data-anansi-reader');"
   "})()"))

;; The content rules the mode compiles: the sheet that styles the state and the
;; script that chooses it, both attributed by the bundle to this mode.
(define (reader-rules session buffer mode)
  "Return the reader mode's content rules: one stylesheet and one article-finding script."
  (list (list (cons "kind" "css") (cons "text" %sheet))
        (list (cons "kind" "script") (cons "text" %script))))

(define (reader-toggle session)
  "Turn reader mode on or off for the focused buffer."
  (if (memq 'reader (buffer-modes (session-buffer session)))
    (disable-mode session 'reader)
    (enable-mode session 'reader)))

(define (define-reader-mode! session)
  "Define reader mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'reader)))
    (define-key keys "C-c R" 'reader-toggle)
    (define-command (session-registry session) 'reader-toggle '()
      "Turn reader mode on or off for the focused buffer."
      reader-toggle
      #:interactive '())
    (define-mode (session-modes session) 'reader
      "Show the page's article in a quiet, readable column, or say why it cannot."
      #:keymap keys
      #:priority 30
      #:capabilities '()
      #:content reader-rules)))
