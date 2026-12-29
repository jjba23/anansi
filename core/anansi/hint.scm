;; anansi -- the keyboard-driven way to reach what a page shows: element hints and headings
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page is a picture, and a person who does not use a pointer has to guess where
;; a link is.  Nyxt's answer -- and Vimium's, and Emacs's `ace-link' before them --
;; is **hints**: press one key, every link and control the page offers gets a short
;; label drawn over it, type the label, and the browser follows it.  The same idea
;; reads a long article as an outline: collect the page's headings, offer them in a
;; prompt, and scroll to the one that was chosen.
;;
;; *Why a page script and not a parser.*  The core has no HTML parser on purpose
;; (`README.md`, "What is anansi?"): what is rendered is the engine's, and what is
;; visible is decided by CSS and the layout the engine computed.  So the page is
;; asked -- one `view.command` `evaluate' -- for the elements it is *showing*, and
;; the answer comes back as JSON the core parses with `(json)'.  That is the same
;; path `(anansi password)' fills a login form with and `(anansi characters)' inserts
;; a glyph through: a script the core builds, a value the engine answers, and a
;; refusal by name when the page said something the core cannot read.
;;
;; *Why the labels are drawn by the page.*  A label has to sit on the element it
;; names, and the element's rectangle is the engine's layout, not the chrome's.
;; Painting the labels in the document itself means every engine shows them the
;; same way, no new capability crosses the engine contract, and the labels are gone
;; the moment the page navigates -- which is what makes a stale label impossible to
;; act on: the follow script refuses by name when the element it named is no
;; longer there.
;;
;; *What is deliberately not here.*  No policy, no prompt and no session: this
;; module is scripts, labels, records and parsers, so a test can read the label
;; alphabet and a parse without a browser, a display or a core.  Which command
;; offers the hints, what a chosen row does and when the labels are cleared is
;; `(anansi session)`'s.  Nothing here does I/O or names an OS (invariant 12).

(define-module (anansi hint)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (ice-9 format)
  #:use-module (json)
  #:export (hint-label
            hint-label-count
            make-hint
            hint?
            hint-label-of
            hint-kind
            hint-text
            hint-url
            hint-link?
            hint-collect-script
            hint-follow-script
            hint-clear-script
            parse-hints
            parse-hint-frames
            make-heading
            heading?
            heading-level
            heading-text
            heading-collect-script
            heading-scroll-script
            parse-headings))

(define (refuse procedure message . arguments)
  (apply scm-error 'hint-error procedure message arguments (list #f)))

;; ====== The label alphabet ======

;; How many labels the alphabet can spell: the 26 single letters and then the
;; 676 pairs, which is more elements than a page can show at once and small
;; enough that a two-letter label is always enough.  A page that offered more is
;; cut to this many and the prompt's count says so.
(define %label-count
  (+ 26 (* 26 26)))

;; The letter a number from 0 through 25 stands for.
(define (label-letter index)
  (integer->char (+ (char->integer #\a) index)))

(define (hint-label-count)
  "Return how many hint labels the alphabet spells.

The alphabet is the 26 single letters and the 676 two-letter labels, in the
order a person reads them: @code{a} through @code{z}, then @code{aa} through
@code{zz}.  A page with more visible elements than this is cut to the first this
many, which is why the number is a procedure and not a promise buried in the
scripts."
  %label-count)

(define (hint-label index)
  "Return the hint label for INDEX, counting from 0.

Indexes below 26 are the single letters @code{a} through @code{z}; the rest are
two letters, @code{aa} through @code{zz}, so the label a page draws and the
label the prompt offers are the same string.  An index outside the alphabet is
refused by name rather than wrapped: a wrapped label would name two elements.

@example
(hint-label 0)
@result{} \"a\"
(hint-label 26)
@result{} \"aa\"
@end example"
  (unless (and (integer? index) (>= index 0) (< index %label-count))
    (refuse 'hint-label
            "a hint label's index is a whole number from 0 through ~a, not ~s"
            (1- %label-count)
            index))
  (if (< index 26)
    (string (label-letter index))
    (let ((rest (- index 26)))
      (string (label-letter (quotient rest 26))
              (label-letter (remainder rest 26))))))

;; ====== One hint ======

;; What the collect script found and the core reads back: the label drawn over
;; the element, what kind of control the element is, the text it shows and, for
;; a link, the absolute address it points at.
(define-record-type <hint>
  (%make-hint label kind text url)
  hint?
  (label %hint-label)
  (kind %hint-kind)
  (text %hint-text)
  (url %hint-url))

(define* (make-hint label kind text #:key (url #f))
  "Return a hint for the element LABEL drew a box over.

LABEL is the label the page drew, KIND is what the element is -- @code{link},
@code{button} or @code{field} -- TEXT is the text the element shows (it may be an
empty string) and URL is the absolute address a link points at, or @code{#f} for
an element that goes nowhere."
  (unless (and (string? label) (> (string-length label) 0))
    (refuse 'make-hint "a hint's label is a non-empty string, not ~s" label))
  (unless (memq kind '(link button field))
    (refuse 'make-hint
            "a hint's kind is link, button or field, not ~s"
            kind))
  (unless (string? text)
    (refuse 'make-hint "a hint's text is a string, not ~s" text))
  (unless (or (not url) (string? url))
    (refuse 'make-hint "a hint's URL is a string or #f, not ~s" url))
  (%make-hint label kind text url))

(define (hint-label-of hint)
  "Return @var{hint}'s label, the string drawn over the element and typed to pick it."
  (unless (hint? hint)
    (refuse 'hint-label-of "a hint is expected here, not ~s" hint))
  (%hint-label hint))

(define (hint-kind hint)
  "Return @var{hint}'s kind: @code{link}, @code{button} or @code{field}."
  (unless (hint? hint)
    (refuse 'hint-kind "a hint is expected here, not ~s" hint))
  (%hint-kind hint))

(define (hint-text hint)
  "Return @var{hint}'s text, the words the element shows, cut by the page script."
  (unless (hint? hint)
    (refuse 'hint-text "a hint is expected here, not ~s" hint))
  (%hint-text hint))

(define (hint-url hint)
  "Return @var{hint}'s URL: the absolute address of a link, or @code{#f} when it has none."
  (unless (hint? hint)
    (refuse 'hint-url "a hint is expected here, not ~s" hint))
  (%hint-url hint))

(define (hint-link? hint)
  "Return @code{#t} when @var{hint} is a link with an address to open.

It is the question `hint-new-tab' asks: a button or a field can be followed in the
page it is on, and only a link can be opened in a tab of its own."
  (unless (hint? hint)
    (refuse 'hint-link? "a hint is expected here, not ~s" hint))
  (and (eq? (%hint-kind hint) 'link)
    (string? (%hint-url hint))
    (> (string-length (%hint-url hint)) 0)))

;; ====== The page scripts ======

;; A JSON string is a JavaScript string literal, so a label or a selector that
;; carries a quote cannot end the literal early.  This is the reason the module
;; imports `(json)'.
(define (js-string value)
  (scm->json-string value))

;; How much of an element's text the page sends back.  A link whose text is a
;; paragraph would otherwise carry that paragraph in every row and over the whole
;; wire; a row of a prompt shows one line, so the page cuts it there.
(define %text-length 120)

;; The one attribute the page marks its own boxes with, so a second collection
;; removes the last one and never hints the label it drew a moment ago.
(define %marker-attribute "data-anansi-hint")

;; The class the label boxes carry: the `hint-label' face's class, so the sheet
;; the collect script injects from that face reaches every box (ADR-094's
;; update).
(define %label-class "anansi-hint-label")

;; The attribute the injected label sheet is marked with, so a clear removes it
;; with the boxes it styled.
(define %style-attribute "data-anansi-hint-style")

;; The selector the collect script reads: every element a keyboard user can act
;; on -- links, buttons, form controls, `summary' (which opens a `details'),
;; and the ARIA roles a scripted page uses instead of the native tags.
(define %hintable-selector
  (string-append
   "a[href],button,input:not([type=hidden]),select,textarea,summary,"
   "[role=link],[role=button]"))

;; The selector the heading script reads: the six heading levels and the ARIA
;; heading role.
(define %heading-selector "h1,h2,h3,h4,h5,h6,[role=heading]")

;; The prologue the heading collect script uses: an expression that opens a
;; function, removes the boxes a previous run painted, and defines the helpers a
;; heading collection needs -- `visible' (an element is worth a row when it has
;; a box), `words' (the words it shows, cut to `%text-length') and `label'.
(define (collect-prologue)
  (string-append
   "(function(){"
   "const boxes=function(){"
   "document.querySelectorAll(" (js-string (string-append "[" %marker-attribute "]"))
   ").forEach(function(box){box.remove();});};"
   "boxes();"
   "const visible=function(element){"
   "const rect=element.getBoundingClientRect();"
   "if(rect.width<1||rect.height<1){return false;}"
   "const style=window.getComputedStyle(element);"
   "return style.visibility!=='hidden'&&style.display!=='none';};"
   "const words=function(element){"
   "const raw=(element.innerText||element.value||element.placeholder||"
   "element.getAttribute('aria-label')||element.getAttribute('title')||"
   "element.getAttribute('alt')||'').replace(/\\s+/g,' ').trim();"
   "return raw.length>" (number->string %text-length)
   "?raw.slice(0," (number->string (- %text-length 1)) ")+'\\u2026':raw;};"
   "const label=function(index){"
   "const letters='abcdefghijklmnopqrstuvwxyz';"
   "if(index<26){return letters[index];}"
   "const rest=index-26;"
   "return letters[Math.floor(rest/26)]+letters[rest%26];};"
   "const paint=function(element,mark){"
   "const rect=element.getBoundingClientRect();"
   "const box=document.createElement('div');"
   "box.setAttribute(" (js-string %marker-attribute) ",mark);"
   "box.textContent=mark;"
   "box.style.cssText='position:fixed;z-index:2147483647;left:'+"
   "Math.max(0,rect.left)+'px;top:'+Math.max(0,rect.top)+'px;"
   "background:#ffd54f;color:#1a1a1a;font:bold 12px/1.2 monospace;"
   "padding:2px 4px;border-radius:3px;box-shadow:0 1px 3px rgba(0,0,0,.4);"
   "pointer-events:none;';"
   "document.documentElement.appendChild(box);};"))

;; One list of CSS selectors a caller or a mode supplied, refused by name unless
;; it is a list of non-empty strings.  A selector is CSS, not JavaScript, so the
;; script embeds each one as a JSON string.
(define (check-selectors procedure name value)
  (unless (and (list? value)
            (every (lambda (selector)
                     (and (string? selector)
                       (not (string-null? (string-trim-both selector)))))
                   value))
    (refuse procedure "a hint ~a is a list of non-empty CSS selectors, not ~s"
            name value))
  value)

;; The prologue the three hint scripts share: it opens a function, defines
;; `documents' -- the page and every visible same-origin frame, plus the names of
;; the cross-origin frames it could not read -- defines `clear' (which removes
;; every box and injected sheet from all of them), injects the stylesheet CSS
;; (rendered from the `hint-label' face) into a document, and defines the
;; helpers a collection needs: `visible', `excluded' (a mode's selectors),
;; `words', `label' and `paint' (a box at the element's corner, above the page
;; and never a pointer target, so the page keeps its own clicks).
(define* (hint-prologue css include exclude #:key (class %label-class))
  (let ((selector (string-join (cons %hintable-selector include) ", "))
        (style-selector (string-append "style[" %style-attribute "]")))
    (string-append
     "(function(){"
     "const MARKER=" (js-string %marker-attribute) ";"
     "const CLASS=" (js-string class) ";"
     "const CSS=" (js-string css) ";"
     "const SELECTOR=" (js-string selector) ";"
     "const EXCLUDES=" (js-string (list->vector exclude)) ";"
     "const visible=function(element){"
     "const rect=element.getBoundingClientRect();"
     "if(rect.width<1||rect.height<1){return false;}"
     "const style=(element.ownerDocument.defaultView||window).getComputedStyle(element);"
     "return style.visibility!=='hidden'&&style.display!=='none';};"
     "const collectDocs=function(root,docs,blocked){"
     "const frames=root.querySelectorAll('iframe');"
     "for(let i=0;i<frames.length;i++){"
     "const frame=frames[i];"
     "if(!visible(frame)){continue;}"
     "let doc=null;"
     "try{doc=frame.contentDocument;}catch(error){doc=null;}"
     "if(doc&&doc.documentElement){docs.push(doc);collectDocs(doc,docs,blocked);}"
     "else{blocked.push(frame.getAttribute('src')||frame.getAttribute('name')||"
     "('frame '+(blocked.length+1)));}"
     "}};"
     "const documents=function(){"
     "const docs=[document];const blocked=[];"
     "collectDocs(document,docs,blocked);"
     "return {docs:docs,blocked:blocked};};"
     "const clear=function(){"
     "const roots=documents().docs;"
     "for(let i=0;i<roots.length;i++){"
     "const doc=roots[i];"
     "doc.querySelectorAll('['+MARKER+']').forEach(function(box){box.remove();});"
     "doc.querySelectorAll(" (js-string style-selector) ")"
     ".forEach(function(sheet){sheet.remove();});"
     "}"
     "window.__anansiHints=[];};"
     "const style=function(doc){"
     "if(!CSS){return;}"
     "let sheet=doc.querySelector(" (js-string style-selector) ");"
     "if(!sheet){sheet=doc.createElement('style');"
     "sheet.setAttribute(" (js-string %style-attribute) ",'');"
     "(doc.head||doc.documentElement).appendChild(sheet);}"
     "sheet.textContent=CSS;};"
     "const excluded=function(element){"
     "for(let i=0;i<EXCLUDES.length;i++){"
     "try{if(element.closest(EXCLUDES[i])){return true;}}catch(error){}"
     "}"
     "return false;};"
     "const words=function(element){"
     "const raw=(element.innerText||element.value||element.placeholder||"
     "element.getAttribute('aria-label')||element.getAttribute('title')||"
     "element.getAttribute('alt')||'').replace(/\\s+/g,' ').trim();"
     "return raw.length>" (number->string %text-length)
     "?raw.slice(0," (number->string (- %text-length 1)) ")+'\\u2026':raw;};"
     "const label=function(index){"
     "const letters='abcdefghijklmnopqrstuvwxyz';"
     "if(index<26){return letters[index];}"
     "const rest=index-26;"
     "return letters[Math.floor(rest/26)]+letters[rest%26];};"
     "const paint=function(element,mark,doc){"
     "const rect=element.getBoundingClientRect();"
     "const box=doc.createElement('div');"
     "box.setAttribute(MARKER,mark);"
     "box.className=CLASS;"
     "box.textContent=mark;"
     "box.style.cssText='position:fixed;z-index:2147483647;left:'+"
     "Math.max(0,rect.left)+'px;top:'+Math.max(0,rect.top)+'px;"
     "pointer-events:none;';"
     "doc.documentElement.appendChild(box);};")))

(define* (hint-collect-script #:key (css "") (include '()) (exclude '())
                              (class %label-class))
  "Return the JavaScript expression that labels the page's elements and lists them.

The script removes the boxes and injected sheet a previous run painted, injects
@var{css} (the stylesheet the `hint-label' face renders to) into each document
it reads, and finds every visible element in the hinting selector -- links,
buttons, form controls, @code{summary} and the ARIA @code{link} and
@code{button} roles -- in document order across the page and every visible
same-origin frame.  @var{class} is the CSS class each label box wears (the
`hint-label' face's class).  @var{include} is a list of extra CSS selectors a
mode added; an element that matches an @var{exclude} selector, or sits inside
one, is skipped.  Each label is painted at its element's corner, the elements
stay in @code{window.__anansiHints} under their labels, and the script answers
a JSON object with a @code{\"hints\"} array of @code{\"label\"}, @code{\"kind\"},
@code{\"text\"} and @code{\"url\"} objects and a @code{\"frames\"} array naming
every cross-origin frame it could not read.  A kind is @code{link}, @code{button}
or @code{field}; a link's @code{url} is its absolute address and every other
kind's is null, and the labels are the vocabulary `hint-label' spells, so the box
a page draws and the row the prompt offers name the same element."
  (unless (string? css)
    (refuse 'hint-collect-script "a hint stylesheet is a string, not ~s" css))
  (unless (and (string? class) (not (string-null? (string-trim-both class))))
    (refuse 'hint-collect-script "a hint label class is a non-empty string, not ~s"
            class))
  (check-selectors 'hint-collect-script "include" include)
  (check-selectors 'hint-collect-script "exclude" exclude)
  (string-append
   (hint-prologue css include exclude #:class class)
   "clear();"
   "const roots=documents();"
   "for(let d=0;d<roots.docs.length;d++){style(roots.docs[d]);}"
   "const store=[];"
   "window.__anansiHints=store;"
   "const found=[];"
   "collect: for(let d=0;d<roots.docs.length;d++){"
   "const doc=roots.docs[d];"
   "const elements=Array.prototype.slice.call(doc.querySelectorAll(SELECTOR));"
   "for(let index=0;index<elements.length;index++){"
   "if(store.length>=" (number->string %label-count) "){break collect;}"
   "const element=elements[index];"
   "if(!visible(element)||excluded(element)){continue;}"
   "const name=element.tagName.toLowerCase();"
   "const role=(element.getAttribute('role')||'').toLowerCase();"
   "const kind=(name==='a'||role==='link')?'link':"
   "((name==='input'||name==='select'||name==='textarea')?'field':'button');"
   "const mark=label(store.length);"
   "store.push({element:element,label:mark});"
   "paint(element,mark,doc);"
   "found.push({label:mark,kind:kind,text:words(element),"
   "url:(kind==='link'&&element.href)?String(element.href):null});"
   "}}"
   "return JSON.stringify({hints:found,frames:roots.blocked});})()"))

(define (hint-follow-script label)
  "Return the JavaScript expression that acts on the element LABEL names.

The script looks the element up in the store the collect script filled, removes
every label box and injected sheet from the page and its same-origin frames, and
clicks the element, which activates a link, presses a button or focuses a field
the way a pointer would.  It answers @code{followed} when the element was there
and @code{stale} when it was not: a page that changed since the labels were
painted cannot be acted on by a label that no longer names anything."
  (unless (and (string? label) (> (string-length label) 0))
    (refuse 'hint-follow-script
            "a hint's label is a non-empty string, not ~s"
            label))
  (string-append
   (hint-prologue "" '() '())
   "const label=" (js-string label) ";"
   "const store=window.__anansiHints||[];"
   "const entry=store.filter(function(item){return item.label===label;})[0];"
   "clear();"
   "if(!entry||!entry.element||!entry.element.isConnected){return 'stale';}"
   "entry.element.click();"
   "return 'followed';})()"))

(define (hint-clear-script)
  "Return the JavaScript expression that removes every hint label the page drew.

It removes the boxes and the injected label sheet from the page and its
same-origin frames, and answers @code{cleared} whatever the page held, so a
prompt that closes on a page that navigated away in the meantime is not an
error."
  (string-append
   (hint-prologue "" '() '())
   "clear();"
   "return 'cleared';})()"))

;; ====== Reading the answer ======

;; One field of a hint object, refused by name when it is not the string (or the
;; null a link without an address answers) the script writes.
(define (hint-field procedure label name value)
  (unless (or (string? value) (eq? value 'null))
    (refuse procedure
            "the page's hint ~a has a ~a that is not a string: ~s"
            label name value))
  value)

;; The root of a hint collection: an array (the bare form a page may answer)
;; or an object whose `hints' key holds one and whose `frames' key names the
;; cross-origin frames the script could not read.  Anything else is refused by
;; name.
(define (hint-entries procedure text datum)
  (cond
    [(vector? datum) datum]
    [(and (list? datum) (vector? (assoc-ref datum "hints")))
     (assoc-ref datum "hints")]
    [else
      (refuse procedure
              "the page's hint collection is not a JSON array: ~s"
              text)]))

(define (parse-hints text)
  "Return the hints in TEXT, the JSON `hint-collect-script' answers.

An empty array (or an answer with an empty @code{\"hints\"} array) is a page
with nothing to hint and is returned as @code{'()}.  Anything else -- a value
that is not a JSON array or hint object, an entry that is not an object, a
missing label or kind, a kind the core has no word for -- is refused by name,
because a page cannot be trusted to answer the question that was asked and a
half-read hint would draw a row that acts on nothing."
  (unless (string? text)
    (refuse 'parse-hints "a hint collection is a JSON string, not ~s" text))
  (let* ((datum (catch #t
                       (lambda () (json->scm (open-input-string text)))
                       (lambda arguments #f)))
         (entries (hint-entries 'parse-hints text datum)))
    (map (lambda (entry)
           (unless (list? entry)
             (refuse 'parse-hints "a hint entry is a JSON object, not ~s" entry))
           (let ((label (assoc-ref entry "label"))
                 (kind (assoc-ref entry "kind"))
                 (words (assoc-ref entry "text"))
                 (url (assoc-ref entry "url")))
             (unless (and (string? label) (> (string-length label) 0))
               (refuse 'parse-hints "a hint entry has no label: ~s" entry))
             (make-hint label
                        (cond
                          [(equal? kind "link") 'link]
                          [(equal? kind "button") 'button]
                          [(equal? kind "field") 'field]
                          [else (refuse 'parse-hints
                                        "the page's hint ~a is a ~s: not link, button or field"
                                        label kind)])
                        (let ((shown (hint-field 'parse-hints label "text" words)))
                          (if (string? shown) shown ""))
                        #:url (let ((address (hint-field 'parse-hints label "url" url)))
                                (if (string? address) address #f)))))
         (vector->list entries))))

(define (parse-hint-frames text)
  "Return the cross-origin frame names in TEXT, the JSON `hint-collect-script' answers.

Each name is the frame's @code{src}, its @code{name} or a numbered fallback,
so the echo area can say which frame was skipped rather than leaving it out
silently.  A bare JSON array -- a page with no frame report -- or an answer with
no @code{\"frames\"} key is @code{'()}; a frames value that is not an array or a
name that is not a non-empty string is refused by name."
  (unless (string? text)
    (refuse 'parse-hint-frames "a hint collection is a JSON string, not ~s" text))
  (let ((datum (catch #t
                      (lambda () (json->scm (open-input-string text)))
                      (lambda arguments #f))))
    (cond
      [(vector? datum) '()]
      [(list? datum)
       (let ((frames (assoc-ref datum "frames")))
         (cond
           [(or (not frames) (eq? frames 'null)) '()]
           [(vector? frames)
            (map (lambda (name)
                   (unless (and (string? name) (> (string-length name) 0))
                     (refuse 'parse-hint-frames
                             "a hint frame name is a non-empty string, not ~s" name))
                   name)
                 (vector->list frames))]
           [else
             (refuse 'parse-hint-frames
                     "the page's hint frames are not a JSON array: ~s" text)]))]
      [else
        (refuse 'parse-hint-frames
                "the page's hint collection is not a JSON object: ~s" text)])))

;; ====== Headings ======

;; One heading of the page: how deep it is and the words it shows.  It is a value
;; so the prompt that offers them and the script that scrolls to one cannot
;; disagree about which heading is which.
(define-record-type <heading>
  (%make-heading level text)
  heading?
  (level %heading-level)
  (text %heading-text))

(define (make-heading level text)
  "Return a heading for the page's heading at LEVEL that reads TEXT.

LEVEL is a whole number from 1 through 6 -- @code{h1} is 1 -- and TEXT is the
words the heading shows.  The record is what the prompt lists and what
`heading-scroll-script' scrolls to, indexed by the heading's place in the list."
  (unless (and (integer? level) (>= level 1) (<= level 6))
    (refuse 'make-heading
            "a heading's level is a whole number from 1 through 6, not ~s"
            level))
  (unless (string? text)
    (refuse 'make-heading "a heading's text is a string, not ~s" text))
  (%make-heading level text))

(define (heading-level heading)
  "Return @var{heading}'s level: 1 for an @code{h1}, 6 for an @code{h6}."
  (unless (heading? heading)
    (refuse 'heading-level "a heading is expected here, not ~s" heading))
  (%heading-level heading))

(define (heading-text heading)
  "Return @var{heading}'s text, the words it shows."
  (unless (heading? heading)
    (refuse 'heading-text "a heading is expected here, not ~s" heading))
  (%heading-text heading))

(define (heading-collect-script)
  "Return the JavaScript expression that lists the page's headings as JSON.

The script finds every visible element in `%heading-selector' in document order,
keeps the elements in @code{window.__anansiHeadings} -- the index is what
`heading-scroll-script' scrolls to -- and answers a JSON array of
@code{\"level\"} and @code{\"text\"} objects.  A heading the page marks with the
ARIA role answers its @code{aria-level}, defaulting to 2."
  (string-append
   (collect-prologue)
   "const elements=Array.prototype.slice.call("
   "document.querySelectorAll(" (js-string %heading-selector) "));"
   "const store=[];window.__anansiHeadings=store;"
   "const found=[];"
   "for(let index=0;index<elements.length;index++){"
   "const element=elements[index];"
   "if(!visible(element)){continue;}"
   "const text=(element.innerText||element.textContent||'')"
   ".replace(/\\s+/g,' ').trim();"
   "if(!text){continue;}"
   "const name=element.tagName.toLowerCase();"
   "const native=/^h[1-6]$/.test(name)?Number(name.slice(1)):0;"
   "const level=native>0?native:"
   "Math.min(6,Math.max(1,parseInt(element.getAttribute('aria-level'),10)||2));"
   "store.push(element);"
   "found.push({level:level,text:text});}"
   "return JSON.stringify(found);})()"))

(define (heading-scroll-script index)
  "Return the JavaScript expression that scrolls the heading at INDEX into view.

INDEX is the heading's place in the list `heading-collect-script' returned, which
is what the prompt row carries.  The script answers @code{scrolled} when the
heading is still on the page and @code{stale} when the page changed since the
list was read."
  (unless (and (integer? index) (>= index 0))
    (refuse 'heading-scroll-script
            "a heading's index is a whole number, not ~s"
            index))
  (string-append
   "(function(){"
   "const store=window.__anansiHeadings||[];"
   "const element=store[" (number->string index) "];"
   "if(!element||!element.isConnected){return 'stale';}"
   "element.scrollIntoView({block:'start'});"
   "return 'scrolled';})()"))

(define (parse-headings text)
  "Return the headings in TEXT, the JSON array `heading-collect-script' answers.

An empty array is a page with no headings and is returned as @code{'()}.  A value
that is not a JSON array, an entry that is not an object, a level outside 1
through 6 or a text that is not a string is refused by name, so the prompt never
offers a row it cannot name."
  (unless (string? text)
    (refuse 'parse-headings "a heading collection is a JSON string, not ~s" text))
  (let ((datum (catch #t
                      (lambda () (json->scm (open-input-string text)))
                      (lambda arguments #f))))
    (unless (vector? datum)
      (refuse 'parse-headings
              "the page's heading collection is not a JSON array: ~s"
              text))
    (map (lambda (entry)
           (unless (list? entry)
             (refuse 'parse-headings "a heading entry is a JSON object, not ~s" entry))
           (let ((level (assoc-ref entry "level"))
                 (words (assoc-ref entry "text")))
             (unless (and (integer? level) (>= level 1) (<= level 6))
               (refuse 'parse-headings
                       "a heading's level is a whole number from 1 through 6: ~s"
                       entry))
             (unless (string? words)
               (refuse 'parse-headings "a heading's text is a string: ~s" entry))
             (make-heading level words)))
         (vector->list datum))))
