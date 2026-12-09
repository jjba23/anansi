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
(anansi! 'tab-unload-idle 900)        ; unload hidden tabs after 15 minutes
(anansi! 'open-new-tab-policy 'child) ; a page's new tab becomes a child
(anansi! 'strip-position 'horizontal) ; the strip above the page
(anansi! 'strip-width 24)             ; carried until M2-09 draws it
