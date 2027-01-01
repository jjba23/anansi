;; anansi -- the configuration the demo GIF runs with.
;;
;; This is a real config.scm: the browser reads it before it connects, and
;; `anansi --print-config' resolves it through config/key-specs.scm.  The demo
;; script copies this file into its work directory and films both the source
;; and the resolved settings, so the two shots in the GIF describe one file.
;;
;; The rows below are every setting this build knows.  A row a file does not
;; name keeps the key table's default, so this file is also a readable list of
;; what a settings file can say today.

(anansi-config
  (key-scheme 'emacs)          ; C-x prefixes, M-x, C-s
  (theme 'dark)                ; the chrome's stylesheet
  (interface 'browser)         ; tabs on top; try 'emacs for the other shape
  (context-menu 'traditional)  ; right click opens at the pointer; 'emacs uses the bottom prompt
  (frosted-glass #t)           ; translucent surfaces with a backdrop blur
  (blur 12)                    ; blur radius in pixels when glass is on
  (chrome-opacity 85)          ; surface opacity percentage when glass is on
  (accent-color "#d63384")     ; the accent the demo film wears
  (ui-scale 140)               ; the chrome drawn two fifths larger, so the film reads
  (tab-unload-idle 900)        ; unload hidden tabs after 15 minutes
  (open-new-tab-policy 'child) ; a page's new tab becomes a child
  (split-buffer 'same)         ; a split shares the buffer; navigating forks
  (strip-position 'horizontal) ; horizontal, left, right or off
  (strip-width 24)             ; the vertical strip's width in columns
  (back-button 'strip-start)   ; the history buttons: back in the strip, forward
  (forward-button 'mode-line-start)) ; in the mode line (both configurable)
