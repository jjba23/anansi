;; anansi -- the pages the browser shows about itself, spec for
;; `(anansi pages)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M1-04's start page and error page.  Both are SXML values, and both
;; reach an engine through one adapter: `page->html' renders the tree and
;; `page->data-url' percent-encodes it into a URL.  The properties below are
;; about the three things that can go wrong in that path without an engine: a
;; document that is not an HTML resource, text that becomes markup, and an error
;; page that forgets which address failed or hides the engine's reason.
;;
;; Nothing here needs a socket or an engine: these are values and strings, and a
;; test that had to start Chromium to read a page anansi itself writes would
;; be testing the engine's HTML parser, not the page.

(define-module (veritas unit pages)
  #:use-module (veritas veritas)
  #:use-module (anansi pages)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; ====== Tools ======

;; The first position of NEEDLE in HAYSTACK, or #f.  Written as a small wrapper
;; so a property reads as a claim about the document rather than a Guile call.
(define (contains? haystack needle)
  (and (string? haystack) (string? needle) (string-contains haystack needle) #t))

;; How many times NEEDLE appears in HAYSTACK, without overlap.
(define (count-occurrences haystack needle)
  (let loop ((start 0) (count 0))
    (let ((at (string-contains haystack needle start)))
      (if at
        (loop (+ at (string-length needle)) (+ count 1))
        count))))

;; ====== The suite ======

(define pages-suite
  (suite "the pages anansi shows about itself are SXML values"
    (test "page->html writes an HTML document and escapes its text"
      (let ((html (page->html '(html (body (p "a < b & c"))))))
        (assert-true (contains? html "<!DOCTYPE html>")
          #:name "the document starts with the HTML5 doctype")
        (assert-true (contains? html "<html><body><p>")
          #:name "the tree is rendered as elements")
        (assert-true (contains? html "a &lt; b &amp; c")
          #:name "text that looks like markup is escaped, not injected")
        (assert-equal #:expect #f
          #:got (contains? html "< b")
          #:name "and the raw characters are not in the document")))

    (test "page->data-url is the one adapter from SXML to an engine"
      (let ((url (page->data-url '(html (body (p "Hi" " & bye"))))))
        (assert-true (contains? url "data:text/html;charset=utf-8,")
          #:name "the media type names HTML and UTF-8")
        (assert-true (contains? url "%3Chtml%3E")
          #:name "the document is percent-encoded, so it can travel in a URL")
        (assert-equal #:expect #f
          #:got (contains? url "<html>")
          #:name "and no raw markup ends the data URL early")))

    (test "the start page names the keys the core binds"
      (let ((page (start-page)))
        (assert-true (list? page)
          #:name "the start page is an SXML tree, not a string")
        (assert-equal #:expect 'html
          #:got (car page)
          #:name "whose document element is html")
        (assert-true (contains? (page->html page) ">g</kbd>")
          #:name "the page names the retry binding that works today")
        (assert-equal #:expect #f
          #:got (contains? (page->html page) "C-x C-+")
          #:name "and leaves out the zoom binding, which waits for an argument prompt")
        (assert-true (contains? (page->html page) "C-x C-f")
          #:name "and the prompt command that opens a URL or search")
        (assert-true (contains? (page->html page) "M-x")
          #:name "and the command palette")
        (assert-true (contains? (page->html page)
                                "with its arguments after it")
          #:name "and says that a command's arguments go on the same line")
        (assert-equal #:expect #f
          #:got (contains? (page->html page) "C-x t 2")
          #:name "the page leaves out the tab-new chord, which waits for a URL argument")
        (assert-true (contains? (page->html page) "M-x new-tab")
          #:name "and names the zero-argument command that opens a new tab")
        (assert-true (contains? (page->html page) "C-x t 0")
          #:name "and the key that closes the active tab")
        (assert-true (contains? (page->html page) "<title>anansi</title>")
          #:name "and its title is the name the mode line shows")
        (assert-equal #:expect "anansi:start"
          #:got (start-page-address)
          #:name "start-page-address is that address")
        (assert-equal #:expect "data:text/html;charset=utf-8,"
          #:got (substring (start-page-url) 0 29)
          #:name "start-page-url is the document's data URL")))

    (test "the start page is configurable and keeps only usable quick links"
      (let* ((page (start-page #:heading "My home"
                               #:message "A calm place to start."
                               #:links '("Docs = https://example.org/docs"
                                         "bad entry"
                                         "Bad scheme = javascript:alert(1)"
                                         "Search = http://example.org/search?a=1=2")
                               #:show-keys? #f))
             (html (page->html page)))
        (assert-true (contains? html "<title>My home</title>")
          #:name "the configured heading is the document's title")
        (assert-true (contains? html "<h1>My home</h1>")
          #:name "and its first heading")
        (assert-true (contains? html "A calm place to start.")
          #:name "the configured message is shown")
        (assert-true (contains? html "href=\"https://example.org/docs\"")
          #:name "a quick link is a real anchor a mouse can click")
        (assert-true (contains? html "http://example.org/search?a=1=2")
          #:name "the URL is kept after the first equals sign")
        (assert-equal #:expect #f
          #:got (contains? html "javascript:")
          #:name "a non-web link is skipped, not rendered")
        (assert-equal #:expect #f
          #:got (contains? html "bad entry")
          #:name "a malformed entry is skipped")
        (assert-equal #:expect #f
          #:got (contains? html ">Keys</h2>")
          #:name "show-keys? #f hides the keyboard table")
        (assert-true (contains? html "Click a tab to switch")
          #:name "the mouse hint stays so the page still says what controls exist")))

    (test "the start page shows recent visits and bookmarks as safe, capped cards"
      (let* ((html
              (page->html
               (start-page
                #:recent
                (list (cons "A <b> & C" "https://example.org/a?x=1&y=2")
                      (cons "bad" "javascript:alert(1)")
                      (cons "duplicate" "https://example.org/a?x=1&y=2")
                      (cons #f "http://example.org/b"))
                #:bookmarks
                (list (cons "Docs & Guide" "https://example.org/docs")
                      (cons "bad bookmark" "data:text/html,x")
                      (cons "docs again" "https://example.org/docs"))
                #:show-keys? #f))))
        (assert-true (contains? html "<h2>Recent visits</h2>")
          #:name "the recent visits card has its own heading")
        (assert-true (contains? html "href=\"https://example.org/a?x=1&amp;y=2\"")
          #:name "a recent visit is an anchor with its escaped URL")
        (assert-true (contains? html "A &lt;b&gt; &amp; C")
          #:name "a title that looks like markup is escaped")
        (assert-true (contains? html "http://example.org/b")
          #:name "a recent visit with no title falls back to its URL")
        (assert-equal #:expect #f
          #:got (contains? html "javascript:")
          #:name "a non-web recent visit is skipped")
        (assert-equal #:expect 1
          #:got (count-occurrences html "href=\"https://example.org/a?x=1&amp;y=2\"")
          #:name "a duplicate recent address is drawn once")
        (assert-true (contains? html "<h2>Bookmarks</h2>")
          #:name "the bookmarks card has its own heading")
        (assert-true (contains? html "Docs &amp; Guide")
          #:name "a bookmark title is escaped")
        (assert-equal #:expect #f
          #:got (contains? html "data:text/html")
          #:name "a non-web bookmark is skipped")
        (assert-equal #:expect 1
          #:got (count-occurrences html "href=\"https://example.org/docs\"")
          #:name "a duplicate bookmark address is drawn once"))
      (let ((html (page->html (start-page #:show-keys? #f))))
        (assert-equal #:expect #f
          #:got (contains? html "<h2>Recent visits</h2>")
          #:name "no recent-visits heading is drawn when the list is empty")
        (assert-equal #:expect #f
          #:got (contains? html "<h2>Bookmarks</h2>")
          #:name "no bookmarks heading is drawn when the list is empty"))
      (let* ((entries (map (lambda (n)
                             (cons (string-append "page " (number->string n))
                                   (string-append "https://example.org/p"
                                                  (number->string n))))
                           (iota 25)))
             (html (page->html (start-page #:recent entries #:show-keys? #f))))
        (assert-equal #:expect 20
          #:got (count-occurrences html "class=\"url\"")
          #:name "a recent-visits card is capped at twenty entries")))

    (test "an empty start-page heading falls back and message can hide"
      (let ((html (page->html (start-page #:heading "" #:message ""))))
        (assert-true (contains? html "<title>anansi</title>")
          #:name "an empty heading falls back to the page's own name")
        (assert-equal #:expect #f
          #:got (contains? html "class=\"lede\"")
          #:name "an empty message renders no empty lede")))

    (test "the error page names the URL, the reason, and the way out"
      (let ((page (error-page "https://example.org/a?b=1" "connection refused"))
            (html (page->html (error-page "https://example.org/a?b=1" "connection refused"))))
        (assert-true (contains? html "https://example.org/a?b=1")
          #:name "the address that failed is repeated for the user")
        (assert-true (contains? html "connection refused")
          #:name "and the engine's own reason is shown")
        (assert-true (contains? html ">g</kbd>")
          #:name "the page names the working key that retries the failed address")
        (assert-true (contains? html "to try again")
          #:name "with the recovery the core can actually perform")
        (assert-true (contains? html "C-x C-f")
          #:name "and offers the prompt command that opens another address")
        (assert-equal #:expect 'html
          #:got (car page)
          #:name "the page is an SXML document like the start page")))

    (test "an error reason cannot become markup"
      (let ((html (page->html (error-page "https://example.org/"
                                          "<script>alert(1)</script>"))))
        (assert-equal #:expect #f
          #:got (contains? html "<script>")
          #:name "the reason is escaped, so an engine sentence cannot inject a script")
        (assert-true (contains? html "&lt;script&gt;")
          #:name "and it is still readable as the sentence it was")))

    (test "an error without a reason leaves the detail paragraph out"
      (let ((html (page->html (error-page "https://example.org/" #f))))
        (assert-equal #:expect #f
          #:got (contains? html "class=\"detail\"")
          #:name "there is no empty detail line when the engine gave no reason")
        (assert-true (contains? html "This page could not be loaded")
          #:name "while the page still says what happened")))

    (test "a long failed URL is abbreviated so the error page stays a URL"
      (let* ((url (string-append "https://example.org/" (make-string 8000 #\a)))
             (data-url (error-page-url url "connection refused")))
        (assert-true (and (< (string-length data-url) 8192) #t)
          #:name "the data URL fits the protocol's URL limit")
        (assert-true (and (string-contains data-url "%E2%80%A6") #t)
          #:name "and the page marks the address it shortened")))

    (test "the worst characters cannot push the error page past the URL limit"
      ;; Escaping happens twice -- HTML first, then percent-encoding -- so a
      ;; character count is not a bound on the finished URL.  A page of quotes,
      ;; ampersands and CJK is the shape that caught the fixed 512 limit; the
      ;; builder has to shorten the text until the encoded document fits.
      (let* ((quotes (make-string 600 #\"))
             (ampersands (make-string 600 #\&))
             (cjk (make-string 600 #\中))
             (worst (error-page-url quotes ampersands))
             (wide (error-page-url cjk cjk)))
        (assert-true (and (< (string-length worst) 8192) #t)
          #:name "quotes and ampersands still fit the protocol's URL limit")
        (assert-true (and (< (string-length wide) 8192) #t)
          #:name "and so does non-ASCII text, which encodes three bytes a character")
        (assert-true (and (string-contains worst "%E2%80%A6") #t)
          #:name "the page still marks that it abbreviated")))

    (test "error-page-url is exactly the data URL of the error page"
      (assert-equal #:expect (page->data-url (error-page "https://example.org/" "boom"))
        #:got (error-page-url "https://example.org/" "boom")
        #:name "the session asks for the page and the adapter asks for the URL"))

    (test "the crash page names the address, the reason, and the way back"
      (let ((page (crash-page "https://example.org/a?b=1"
                              "the renderer process crashed"))
            (html (page->html (crash-page "https://example.org/a?b=1"
                                          "the renderer process crashed"))))
        (assert-true (contains? html "https://example.org/a?b=1")
          #:name "the address the buffer keeps is shown to the user")
        (assert-true (contains? html "the renderer process crashed")
          #:name "and so is the engine's own sentence about the end")
        (assert-true (contains? html ">R</kbd>")
          #:name "the page names the working key that restarts it")
        (assert-true (contains? html "to restart the page")
          #:name "with the recovery the core can actually perform")
        (assert-true (contains? html "address is kept")
          #:name "and says the address survives, so R is not a new visit")
        (assert-true (contains? html "C-x C-f")
          #:name "and offers the prompt command that opens another address")
        (assert-equal #:expect 'html
          #:got (car page)
          #:name "the page is an SXML document like the start and error pages")))

    (test "a crash page without a reason still says what happened"
      (let ((html (page->html (crash-page "https://example.org/" #f))))
        (assert-true (contains? html "renderer stopped")
          #:name "the page does not depend on the engine to explain the crash")
        (assert-equal #:expect #f
          #:got (contains? html "<p class=\"detail\">")
          #:name "and shows no empty detail line when the engine gave no sentence")))

    (test "crash-page-url is exactly the data URL of the crash page"
      (assert-equal #:expect
        (page->data-url (crash-page "https://example.org/" "boom"))
        #:got (crash-page-url "https://example.org/" "boom")
        #:name "the session asks for the page and the adapter asks for the URL"))

    (test "a long crash reason is abbreviated so the crash page stays a URL"
      ;; The crash page has the error page's budget: a termination status is
      ;; engine text and can be long, so it is shortened until the finished URL
      ;; fits what the protocol can send.
      (let* ((reason (make-string 8000 #\a))
             (data-url (crash-page-url "https://example.org/" reason)))
        (assert-true (and (< (string-length data-url) 8192) #t)
          #:name "the data URL fits the protocol's URL limit")
        (assert-true (and (string-contains data-url "%E2%80%A6") #t)
          #:name "and the page marks the sentence it shortened")))))

(define (spec)
  (veritas-run pages-suite))
