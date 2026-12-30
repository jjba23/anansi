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

(anansi! 'key-scheme 'emacs)          ; C-x prefixes, M-x, C-s
(anansi! 'theme 'dark)                ; the chrome's stylesheet
(anansi! 'interface 'browser)         ; tabs on top; try 'emacs for the other shape
(anansi! 'context-menu 'traditional)  ; right click opens at the pointer; 'emacs uses the bottom prompt
(anansi! 'frosted-glass #t)           ; translucent surfaces with a backdrop blur
(anansi! 'blur 12)                    ; blur radius in pixels when glass is on
(anansi! 'chrome-opacity 85)          ; surface opacity percentage when glass is on
(anansi! 'accent-color "#d63384")     ; the accent the demo film wears
(anansi! 'ui-scale 140)               ; the chrome drawn two fifths larger, so the film reads
(anansi! 'tab-unload-idle 900)        ; unload hidden tabs after 15 minutes
(anansi! 'open-new-tab-policy 'child) ; a page's new tab becomes a child
(anansi! 'split-buffer 'same)         ; a split shares the buffer; navigating forks
(anansi! 'strip-position 'horizontal) ; horizontal, left, right or off
(anansi! 'strip-width 24)             ; the vertical strip's width in columns
