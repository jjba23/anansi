;; anansi -- the no-autoplay mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A page whose media waits to be asked before it plays (the AutoplayStopper
;; extension's job).
;;
;; One content script: when the document has finished it clears the `autoplay'
;; attribute from every video and audio element, pauses the ones that already
;; started, and watches the body so media a single-page app adds later gets the
;; same treatment.  It does not refuse a click on a play button: the person's
;; own gesture runs the page's own control, which is the difference between
;; stopping autoplay and breaking playback.

(define-module (anansi modes no-autoplay)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (no-autoplay-rules
            define-no-autoplay-mode!))

;; The script.  `paused' counts what this pass stopped, so a test can see the
;; script's return value and the page's data attribute agree.
(define %script
  (string-append
   "(function(){"
   "var media=document.querySelectorAll('video, audio');"
   "var paused=0;"
   "function stop(element){"
   "if(!element){return;}"
   "element.autoplay=false;"
   "element.removeAttribute('autoplay');"
   "try{element.pause();paused=paused+1;}catch(error){}"
   "}"
   "for(var i=0;i<media.length;i++){stop(media[i]);}"
   "if(document.body&&!window.__anansiNoAutoplayWatch){"
   "window.__anansiNoAutoplayWatch=new MutationObserver(function(records){"
   "for(var r=0;r<records.length;r++){"
   "var added=records[r].addedNodes;"
   "for(var n=0;n<added.length;n++){"
   "var node=added[n];"
   "if(node.nodeType!==1){continue;}"
   "if(node.matches&&node.matches('video, audio')){stop(node);}"
   "if(node.querySelectorAll){"
   "var children=node.querySelectorAll('video, audio');"
   "for(var c=0;c<children.length;c++){stop(children[c]);}"
   "}"
   "}"
   "}"
   "});"
   "window.__anansiNoAutoplayWatch.observe(document.body,{"
   "childList:true,subtree:true});"
   "}"
   "document.documentElement.setAttribute('data-anansi-no-autoplay',"
   "paused>0?'paused':'none');"
   "return paused;"
   "})()"))

(define (no-autoplay-rules session buffer mode)
  "Return the no-autoplay mode's content rules: one script that stops autoplay."
  (list (list (cons "kind" "script") (cons "text" %script))))

(define (no-autoplay-toggle session)
  "Turn the no-autoplay mode on or off for the focused buffer."
  (if (memq 'no-autoplay (buffer-modes (session-buffer session)))
    (disable-mode session 'no-autoplay)
    (enable-mode session 'no-autoplay)))

(define (define-no-autoplay-mode! session)
  "Define the no-autoplay mode and its toggle command in @var{session}."
  (let ((keys (make-keymap 'no-autoplay)))
    (define-key keys "C-c T" 'no-autoplay-toggle)
    (define-command (session-registry session) 'no-autoplay-toggle '()
      "Turn the no-autoplay mode on or off for the focused buffer."
      no-autoplay-toggle
      #:interactive '())
    (define-mode (session-modes session) 'no-autoplay
      "Pause page media and clear its autoplay attribute, now and when added later."
      #:keymap keys
      #:priority 34
      #:capabilities '()
      #:content no-autoplay-rules)))
