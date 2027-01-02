;; anansi -- the pages the browser shows about itself (README.md, the object model; task M1-04).
;;
;; A page is an SXML document and nothing else: a list whose head is an element
;; and whose tail is its children, exactly as `(sxml simple)' reads one.  The
;; start page, the page shown when a load fails and the page shown when a
;; renderer ends are values in this module, so a test can compare the tree
;; without parsing HTML and a later mode can build a page from the same pieces.
;;
;; *Why data URLs and not an anansi scheme.*  The engine is the authority on
;; what it can display, and every engine this tree names understands a data URL;
;; a private scheme would need a request handler in the host before the start
;; page could be seen at all.  `page->data-url' is therefore the one adapter
;; between the SXML tree and the engine, and it percent-encodes the document so
;; that a URL in an error page cannot end the data URL early.
;;
;; *The address and the document are two different things.*  The buffer keeps a
;; readable address (`anansi:start', or the URL that failed to load) while the
;; engine loads the data URL the document compiles to.  That keeps the mode line
;; and the visit tree (M1-08) about places a person recognises instead of a few
;; kilobytes of percent-encoded HTML, and it is why the session records both.
;;
;; Nothing here reads a file, names an OS or opens a socket: the module is a
;; pure function from arguments to a document (invariant 12).

(define-module (anansi pages)
  #:declarative? #t
  #:use-module (sxml simple)
  #:use-module (web uri)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (page->html
            page->data-url
            start-page
            start-page-url
            start-page-address
            rows-page
            rows-page-url
            error-page
            error-page-url
            crash-page
            crash-page-url))

;; The address a buffer shows while it is on the start page.  It is a URL with a
;; scheme so that the protocol's `$defs.url' accepts it, and it is never handed
;; to an engine: the engine gets `start-page-url', which is the document.
(define %start-address
  "anansi:start")

;; The stylesheet every page carries.  It is inline because an internal page
;; that fetched a stylesheet would depend on a network the page exists to work
;; without, and it is deliberately small because this is chrome-adjacent text,
;; not a design system.
(define %styles
  (string-append
   "html { color-scheme: light dark; }"
   "body { margin: 3rem auto; max-width: 44rem; padding: 0 1.5rem;"
   " font: 1rem/1.55 system-ui, sans-serif; }"
   "h1 { font-size: 2.2rem; margin-bottom: .2rem; }"
   "h2 { font-size: 1.15rem; margin-top: 2.2rem; }"
   ".lede { color: #555; margin-top: 0; }"
   "dl { display: grid; grid-template-columns: max-content 1fr; gap: .45rem 1.2rem; }"
   "dt { margin: 0; }"
   "dd { margin: 0; }"
   "kbd { border: 1px solid #999; border-radius: .25rem; padding: .05rem .35rem;"
   " font: .9em ui-monospace, monospace; }"
   "code { font: .95em ui-monospace, monospace; overflow-wrap: anywhere; }"
   ".detail { border-left: .25rem solid #c77; padding-left: .8rem; color: #755; }"
   ".links { list-style: none; padding: 0; display: grid; gap: .6rem; }"
   ".links a { display: block; padding: .7rem .9rem; border: 1px solid #999;"
   " border-radius: .5rem; text-decoration: none; color: inherit; }"
   ".links a:hover { background: rgba(127, 127, 127, 0.16); }"
   ".links .url { display: block; color: #667; font-size: .85rem; }"
   ".hint { color: #555; }"
   ".foot { color: #666; margin-top: 2.4rem; font-size: .9rem; }"))

;; One document around BODY, with TITLE in the head.  The title is what the
;; engine reports back as `view.title-changed', so it is the page's name and not
;; decoration: `anansi' for the start page, and the sentence a failed load
;; reads on the mode line.
(define (document title body)
  `(html
    (head
     (meta (@ (charset "utf-8")) "")
     (meta (@ (name "viewport") (content "width=device-width, initial-scale=1")) "")
     (title ,title)
     (style ,%styles))
    (body ,@body)))

(define (page->html page)
  "Return @var{page} as an HTML document, as a string.

@var{page} is an SXML tree -- an element such as @code{(html ...)} -- and the
answer is the document the engine loads, starting with the HTML5 doctype.
`(sxml simple)' does the escaping, so a URL or an error sentence that contains
@code{<}, @code{&} or a quote is text in the page rather than markup.

@example
(page->html '(html (body (p \"Hello\"))))
@result{} \"<!DOCTYPE html>\\n<html><body><p>Hello</p></body></html>\""
  (string-append
   "<!DOCTYPE html>\n"
   (call-with-output-string
     (lambda (port) (sxml->xml page port)))))

(define (page->data-url page)
  "Return @var{page} as a @code{data:} URL an engine can load.

The document is percent-encoded, not base64: Guile's base64 module is not part of
the core's bootstrap and a data URL is allowed to carry an escaped document.  The
media type names UTF-8 because the pages carry typographic punctuation, and the
escaping is what keeps a URL inside the document from looking like the end of the
data URL.

@example
(page->data-url '(html (body (p \"Hi\"))))
@result{} \"data:text/html;charset=utf-8,%3Chtml%3E...\""
  (string-append "data:text/html;charset=utf-8,"
                 (uri-encode (page->html page))))

(define (start-page-link-pairs links)
  "Return the valid (LABEL . URL) pairs in LINKS, in order.

Each entry is a string written @code{Label = URL}.  The label and URL are
trimmed, the URL must begin with @code{https://} or @code{http://}, and any
entry that is not a string or does not name a usable link is skipped rather
than rendered as broken markup."
  (filter-map
   (lambda (entry)
     (and (string? entry)
       (let* ((at (string-index entry #\=))
              (label (and at (string-trim-both (substring entry 0 at))))
              (url (and at (string-trim-both (substring entry (1+ at))))))
         (and label url
           (not (string-null? label))
           (not (string-null? url))
           (or (string-prefix? "https://" url)
             (string-prefix? "http://" url))
           (cons label url)))))
   (if (list? links) links '())))

;; A card's title and URL are clipped so one long page title or a URL with a
;; query cannot grow the start document without bound; the URL's own length is
;; capped higher because a real address can be long.
(define %card-title-max 200)
(define %card-url-max 2048)

;; The most cards one section may draw, regardless of what a caller passed.  The
;; `start-page-*-limit` rows cap lower; this is the hard ceiling the page keeps
;; even when it is called directly.
(define %start-page-card-cap 20)

(define (clip-card-text text limit)
  (if (> (string-length text) limit)
    (string-append (substring text 0 (max 0 (- limit 1))) "…")
    text))

(define (web-link? url)
  (and (string? url)
    (or (string-prefix? "https://" url)
      (string-prefix? "http://" url))))

(define (start-page-entry-pairs entries limit)
  "Return at most LIMIT valid (TITLE . URL) cards from ENTRIES.

Each entry is a pair whose car is a title and whose cdr is an address.  A
non-web address (anything but http or https) is skipped, a blank or non-string
title falls back to the address, a duplicate address appears once, and the
title and URL are clipped so one long value cannot grow the page without bound.
The answer is capped at `%start-page-card-cap` even when LIMIT asks for more."
  (let ((allowed (if (and (integer? limit) (>= limit 0))
                   (min limit %start-page-card-cap)
                   %start-page-card-cap)))
    (let loop ((rest (if (list? entries) entries '()))
               (seen '())
               (kept '()))
      (if (or (null? rest) (>= (length kept) allowed))
        (reverse kept)
        (let* ((entry (car rest))
               (raw-title (and (pair? entry) (car entry)))
               (raw-url (and (pair? entry) (cdr entry)))
               (url (and (string? raw-url) (string-trim-both raw-url)))
               (title (and (string? raw-title) (string-trim-both raw-title))))
          (if (and (web-link? url) (not (member url seen)))
            (loop (cdr rest)
                  (cons url seen)
                  (cons (cons (clip-card-text
                               (if (and title (not (string-null? title)))
                                 title
                                 url)
                               %card-title-max)
                              (clip-card-text url %card-url-max))
                        kept))
            (loop (cdr rest) seen kept)))))))

(define (start-page-cards-section title items)
  "Return the SXML section for a start-page card list TITLE, or nothing when empty."
  (if (null? items)
    '()
    `((h2 ,title)
      (ul (@ (class "links"))
          ,@(map (lambda (item)
                   `(li (a (@ (href ,(cdr item)))
                           ,(car item)
                           (span (@ (class "url")) ,(cdr item)))))
                 items)))))

(define* (start-page #:key (heading "anansi")
                     (message "A keyboard-driven browser whose policy is Guile Scheme.")
                     (links '())
                     (recent '())
                     (bookmarks '())
                     (show-keys? #t))
  "Return the start page, as an SXML document.

The page names the keys that start a session, including the two that open a
prompt, so a person who opens the browser with no URL sees something they can do
rather than an empty pane and a list of actions that refuse.  HEADING is the
page's title and heading (empty uses @code{anansi}); MESSAGE is the sentence
under it (empty hides it); LINKS is a list of @code{Label = URL} quick links
that become clickable cards; RECENT and BOOKMARKS are lists of @code{(TITLE .
URL)} cards, filtered to web addresses and capped; SHOW-KEYS? @code{#f} hides
the keyboard table for a mouse-first page.  It is a value, not a file: the
session builds it from its configuration and its own trees whenever it shows or
returns to the start page."
  (let* ((title (if (and (string? heading) (not (string-null? heading)))
                  heading
                  "anansi"))
         (lede (and (string? message) message))
         (items (start-page-link-pairs links))
         (recent-items (start-page-entry-pairs recent %start-page-card-cap))
         (bookmark-items (start-page-entry-pairs bookmarks %start-page-card-cap)))
    (document
     title
     `((h1 ,title)
       ,@(if (and lede (not (string-null? lede)))
           `((p (@ (class "lede")) ,lede))
           '())
       ,@(if (null? items)
           '()
           `((h2 "Quick links")
             (ul (@ (class "links"))
                 ,@(map (lambda (item)
                          `(li (a (@ (href ,(cdr item)))
                                  ,(car item)
                                  (span (@ (class "url")) ,(cdr item)))))
                        items))))
       ,@(start-page-cards-section "Recent visits" recent-items)
       ,@(start-page-cards-section "Bookmarks" bookmark-items)
       (p (@ (class "hint"))
          "Click a tab to switch, click its " (kbd "×") " to close it, or click "
          (kbd "+") " in the tab strip for a new tab.")
       ,@(if show-keys?
           `((h2 "Keys")
             (dl (dt (kbd "M-x")) (dd "Choose a command by name, with its arguments after it")
                 (dt (kbd "C-x C-f")) (dd "Open a URL or search")
                 (dt (kbd "M-x new-tab")) (dd "Open a new tab on this page")
                 (dt (kbd "C-x t 0")) (dd "Close the active tab")
                 (dt (kbd "g") " / " (kbd "F5")) (dd "Reload the page")
                 (dt (kbd "C-g")) (dd "Stop the load in progress")
                 (dt (kbd "C-x 2") " / " (kbd "C-x 3")) (dd "Split the pane")
                 (dt (kbd "C-x o")) (dd "Move focus to the next pane")
                 (dt (kbd "C-x C-c")) (dd "Quit")))
           '())
       (p (@ (class "foot"))
          "This page is built from SXML by anansi itself.")))))

(define* (start-page-url #:key (heading "anansi")
                         (message "A keyboard-driven browser whose policy is Guile Scheme.")
                         (links '())
                         (recent '())
                         (bookmarks '())
                         (show-keys? #t))
  "Return the start page as the data URL the engine loads.

HEADING, MESSAGE, LINKS, RECENT, BOOKMARKS and SHOW-KEYS? are passed to
@code{start-page}.  The address the buffer shows is @code{start-page-address};
this is the document behind it.  Keeping the two apart is what lets the mode
line say @code{anansi:start} instead of a percent-encoded HTML document."
  (page->data-url (start-page #:heading heading #:message message
                              #:links links #:recent recent
                              #:bookmarks bookmarks #:show-keys? show-keys?)))

(define (start-page-address)
  "Return the address a buffer shows while it is on the start page.

  It is @code{anansi:start}: a URL with a scheme, as the protocol requires, and a
  name a person can read.  It is not what the engine is given -- that is
  @code{start-page-url} -- because an engine cannot resolve a page that lives in the
  core."
  %start-address)

;; ====== Pages made of rows (M3-07, M3-09) ======

;; A page whose body is a list of text rows: the REPL's transcript and the job
;; table are two views of the same shape, so the shape is written once.
;;
;; Why a data URL and not a chrome area: the rows are *buffer content* a person can
;; scroll, select and keep beside the page they are reading, and an engine already
;; renders text.  A core-owned row list would be a second renderer.
(define (rows-page title rows)
  "Return @var{rows} as an SXML page called @var{title}.

@var{rows} is a list of strings, oldest first; the page puts each one on its own
line in a monospaced block, so a Scheme value's whitespace survives.  The document
is escaped by `page->html' like every other internal page, so a row that contains
markup is text.

An empty row list says so in a sentence rather than rendering an empty page: a
page with nothing on it looks like a page that failed to load."
  (document
   title
   `((h1 ,title)
     ,@(if (null? rows)
         '((p (@ (class "lede")) "Nothing here yet."))
         `((pre ,(string-join rows "\n"))))
     (p (@ (class "foot"))
        "This page is built from SXML by anansi itself."))))

(define (rows-page-url title rows)
  "Return `rows-page' for @var{title} and @var{rows} as the data URL an engine loads.

The text is shortened by the same rule as the error page's, because a transcript
is a person's data and a long one must not make a URL the protocol refuses."
  (fit-page-url (lambda (limit)
                  (page->data-url
                   (rows-page title
                              (map (lambda (row) (abbreviate row limit)) rows))))))

;; An engine's URL can be as long as the protocol allows (8192 characters), and
;; percent-encoding an HTML document expands the worst case several times over:
;; a quote becomes `&quot;' before it is escaped again into `%26quot%3B'.  The
;; limit below is where the *finished data URL* has to stay, not a bound on any
;; one field, because the protocol checks the URL the session sends.  The error
;; page repeats the address for a person, not for a machine, so a long one is
;; shown abbreviated; the buffer keeps the whole URL for reload and the mode line.
(define %protocol-url-limit
  8192)

;; Leave room for the envelope around the URL (the method, view and JSON
;; punctuation) rather than spending the protocol's whole budget on a document.
(define %max-page-url-length
  (- %protocol-url-limit 192))

;; The first limit tried.  It is small enough to read, and `error-page-url'
;; halves it until the encoded document fits `%max-page-url-length', so the
;; pathological characters cannot make a URL the protocol refuses.
(define %error-page-text-limit
  512)

(define (abbreviate text limit)
  (if (> (string-length text) limit)
    (string-append (substring text 0 limit) "…")
    text))

(define* (error-page url reason #:optional (limit %error-page-text-limit))
  "Return the page shown when @var{url} could not be loaded, as SXML.

@var{url} is the address the user asked for and @var{reason} is the engine's own
sentence, or @code{#f} when it gave none.  Both are text in the document, escaped
by `page->html', so a URL carrying query arguments is shown as itself and an
engine's sentence cannot inject markup.

The page is about the failure, not about the engine: it says what could not be
loaded, repeats the reason when there is one, and names the keys that retry the
address or open another one.  A crash is a different event from a load that
failed, so it has its own page (`crash-page') and its own key, `R'."
  (document
   "Page could not be loaded"
   `((h1 "This page could not be loaded")
     (p "anansi could not load " (code ,(abbreviate url limit)) ".")
     ,@(if (and reason (string? reason) (> (string-length reason) 0))
         `((p (@ (class "detail")) ,(abbreviate reason limit)))
         '())
     (p "Press " (kbd "g") " to try again, or " (kbd "C-x C-f")
        " to open another address."))))

;; The crash page shares the error page's budget and its shape: the address and the
;; engine's sentence are text a person reads, and a page that offered a retry key
;; the buffer could not honour would be worse than one that says what happened.
(define* (crash-page url reason #:optional (limit %error-page-text-limit))
  "Return the page shown when the renderer for @var{url} ended, as SXML.

@var{url} is the address the buffer was on and @var{reason} is the engine's own
sentence about the end, or @code{#f} when it gave none.  Both are text in the
document, escaped by `page->html', so an engine's sentence cannot inject markup.

The page is about the crash, not about the engine: it names the address, repeats
the reason when there is one, and says that @kbd{R} restarts the page.  It also
names @kbd{C-x C-f}, because opening another address is the other thing a person
can do without a working renderer.  The buffer keeps the address while this page
is shown, so restarting navigates back to it instead of visiting a new place."
  (document
   "Renderer crashed"
   `((h1 "This page's renderer stopped")
     (p "anansi lost the process that was rendering "
        (code ,(abbreviate url limit)) ".")
     ,@(if (and reason (string? reason) (> (string-length reason) 0))
         `((p (@ (class "detail")) ,(abbreviate reason limit)))
         '())
     (p "Press " (kbd "R") " to restart the page.  Its address is kept, or "
        (kbd "C-x C-f") " to open another address."))))

;; Build a page's data URL at the largest field limit whose finished URL fits the
;; protocol's budget.  Both internal pages repeat a URL and an engine sentence, so
;; the shrinking rule is shared rather than written twice with two bounds that could
;; drift; BUILD is called with the limit and answers the finished data URL.
(define (fit-page-url build)
  (let loop ((limit %error-page-text-limit))
    (let ((url-string (build limit)))
      (if (or (<= (string-length url-string) %max-page-url-length)
            (<= limit 8))
        url-string
        (loop (max 8 (quotient limit 2)))))))

(define (error-page-url url reason)
  "Return the error page for @var{url} and @var{reason} as a data URL.

This is @code{(page->data-url (error-page url reason))}, with the text shortened
until the encoded document fits the protocol's URL budget.  A URL or a reason
made of quotes, ampersands or non-ASCII text expands when it is escaped into
HTML and then percent-encoded, so a fixed character count on the two fields is
not a bound on the result.  The loop halves the text until the finished URL is
under @code{%max-page-url-length}; even the worst character at the smallest
limit leaves the fixed prose well within it."
  (fit-page-url (lambda (limit) (page->data-url (error-page url reason limit)))))

(define (crash-page-url url reason)
  "Return the crash page for @var{url} and @var{reason} as a data URL.

This is the crash page's own document, shortened by the same rule as
@code{error-page-url}: a long address or a wordy termination status must not make
a URL the protocol refuses."
  (fit-page-url (lambda (limit) (page->data-url (crash-page url reason limit)))))
