;; anansi -- the cookie-banner mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A consent banner dismissed before it covers the article (the I don't care
;; about cookies extension's job).
;;
;; Two content rules: a sheet that hides the well-known consent containers, and
;; a script that looks inside each one for a button the site already offers to
;; refuse consent (`Reject', `Decline', `Only necessary', ...), clicks it when
;; it is there, and otherwise hides the container and releases the scroll lock a
;; banner leaves on the page.  The script never invents a choice and never
;; accepts on the person's behalf: a banner with no reject control is hidden,
;; not answered.
;;
;; The selector list is deliberately short and names containers, not the word
;; `cookie' anywhere in the page, so an article about baking is not a banner.

(define-module (anansi modes cookie-banner)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (cookie-banner-rules
            define-cookie-banner-mode!))

;; The sheet that hides the common consent containers while the script decides
;; what to do with the buttons inside them.
(define %sheet
  (string-append
   "#onetrust-banner-sdk, #onetrust-consent-sdk, #CybotCookiebotDialog,\n"
   "#cookie-banner, #cookie-consent, #cookieConsent, #gdpr-banner,\n"
   ".cookie-banner, .cookie-consent, .cookie-notice, .cc-window, .cc-banner {\n"
   "  display: none !important;\n"
   "}\n"))

;; The script.  Attribute selectors use unquoted identifiers so the whole script
;; is a string this file writes without escaping a quote.
(define %script
  (string-append
   "(function(){"
   "var root=document.documentElement;"
   "if(!root){return 'no-root';}"
   "var selectors=['#onetrust-banner-sdk','#onetrust-consent-sdk',"
   "'#CybotCookiebotDialog','#cookie-banner','#cookie-consent',"
   "'#cookieConsent','#gdpr-banner','.cookie-banner','.cookie-consent',"
   "'.cookie-notice','.cc-window','.cc-banner',"
   "'[id*=cookie i][role=dialog]','[class*=cookie i][role=dialog]',"
   "'[aria-label*=cookie i]'];"
   "var reject=/^(reject|decline|deny|refuse|no thanks|only necessary|"
   "necessary only|essential only|only essential|use necessary)/i;"
   "var found=[];"
   "var dismissed=0;"
   "function clickReject(scope){"
   "var buttons=scope.querySelectorAll("
   "'button, a, [role=button], input[type=button], input[type=submit]');"
   "for(var i=0;i<buttons.length;i++){"
   "var label=(buttons[i].innerText||buttons[i].value||'')"
   ".replace(/\\s+/g,' ').trim();"
   "if(reject.test(label)){buttons[i].click();return true;}"
   "}"
   "return false;"
   "}"
   "function dismiss(scope){"
   "if(!clickReject(scope)){"
   "scope.style.setProperty('display','none','important');"
   "}"
   "dismissed=dismissed+1;"
   "}"
   "for(var s=0;s<selectors.length;s++){"
   "var nodes=document.querySelectorAll(selectors[s]);"
   "for(var n=0;n<nodes.length;n++){"
   "if(found.indexOf(nodes[n])>=0){continue;}"
   "found.push(nodes[n]);"
   "dismiss(nodes[n]);"
   "}"
   "}"
   "if(dismissed>0){"
   "[root,document.body].forEach(function(node){"
   "if(node&&node.style){"
   "node.style.setProperty('overflow','auto','important');"
   "}"
   "});"
   "}"
   "root.setAttribute('data-anansi-cookie-banner',"
   "dismissed>0?'dismissed':'none');"
   "return dismissed;"
   "})()"))

(define (cookie-banner-rules session buffer mode)
  "Return the cookie-banner mode's content rules: one sheet and one script."
  (list (list (cons "kind" "css") (cons "text" %sheet))
        (list (cons "kind" "script") (cons "text" %script))))

(define (cookie-banner-toggle session)
  "Turn the cookie-banner mode on or off for the focused buffer."
  (if (memq 'cookie-banner (buffer-modes (session-buffer session)))
    (disable-mode session 'cookie-banner)
    (enable-mode session 'cookie-banner)))

(define (define-cookie-banner-mode! session)
  "Define the cookie-banner mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'cookie-banner)))
    (define-key keys "C-c O" 'cookie-banner-toggle)
    (define-command (session-registry session) 'cookie-banner-toggle '()
      "Turn the cookie-banner mode on or off for the focused buffer."
      cookie-banner-toggle
      #:interactive '())
    (define-mode (session-modes session) 'cookie-banner
      "Hide consent banners and click a site's own reject button when it has one."
      #:keymap keys
      #:priority 24
      #:capabilities '()
      #:content cookie-banner-rules)))
