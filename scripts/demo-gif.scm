;; anansi -- the reproducible demo film: a short GIF and a long video
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Film `maak window' and write one film -- in as many cuts and formats as the
;; run asks for.  The session opens on the start page and then *browses*: live
;; sites fetched over the network, a page glided down under the wheel, a right
;; click on a real page, find in page, a zoom, reader mode, a third site, the
;; visit tree, and the tab strip walked page by page.  Then the browser's own
;; chrome: which-key under a held C-x and C-x 4, the M-x palette and its
;; narrowing, M-x ui-preset listing the shapes the session offers and applying
;; them -- `emacs-vertical' (the strip down the left, the Emacs interface's
;; inverse mode line) and `chrome-glass' (CUA keys, browser chrome, frosted
;; surfaces) -- the frosted glass at 50% over a live page and the same pointer
;; menu with the glass off, the config file and the settings it resolves to, a
;; split of one buffer, a navigation that forks a new buffer so the other pane
;; keeps its page (and the gold accent for a split whose panes show different
;; pages), moving focus, `new-buffer', `switch-buffer-here', `open-url-new-buffer',
;; `C-x 3' (a split to the right) and the windmove chords walking the three
;; panes, the config edited and reloaded under the running browser -- the
;; chrome's theme flips from dark to light, the glass turns on and the right-click
;; menu becomes the Emacs+Vertico bottom prompt -- the next tab's panes kept
;; across the switch, and Chrome DevTools opened with M-x devtools.
;;
;; # Two cuts, two formats
;;
;; The *short cut* is what a README embeds: a curated set of scenes, written as
;; a GIF at 960 pixels wide and 12 frames a second, with a palette made from the
;; film's own colours.  The *long cut* is the whole session, written as an H.264
;; video at the window's own resolution and 30 frames a second, with each scene
;; held a little longer.  One run captures the scenes once and writes either or
;; both: `--format gif', `--format video' or `--format both' (`maak gif' and
;; `maak video' are the two halves).
;;
;; # One feature at a time
;;
;; Every scene has an id and belongs to one or more *features* (which-key,
;; palette, buffers, tabs, vertical, preset, glass, context-menu, config, zoom,
;; history, find, web, start, devtools).
;; `--scenes ID,ID' films exactly those scenes and `--feature NAME' films the
;; feature's, as a GIF or a video or both; `--list' prints the table.  The
;; session still drives every step -- a scene's state is built by the ones before
;; it -- and only the selected scenes are kept, so a two-second GIF of the
;; which-key panel or of Chrome DevTools is one command.
;;
;;   guile scripts/demo-gif.scm [--format gif|video|both] [--out FILE]
;;                              [--video FILE] [--cut short|long]
;;                              [--scenes ID,ID,...] [--feature NAME] [--list]
;;                              [--work DIR] [--config FILE]
;;                              [--display DISPLAY] [--allow-shared-display]
;;
;; # What makes it reproducible, in the sense this tree uses the word
;;
;; - *No network.*  The start page is the core's own SXML page (a data URL), and
;;   the two configuration shots are local files the script generates from
;;   `resources/demo/config.scm' and from `anansi --print-config'.  Nothing a
;;   demo visits can change between runs.
;; - *A display it owns.*  A private Xvfb at a fixed size, depth and DPI, so the
;;   window is mapped at a known rectangle and no other window can cover it.  A
;;   machine without Xvfb can name a display with --display or reuse the one it
;;   has with --allow-shared-display, and the script says which it used.
;; - *A fixed film.*  Each scene is a live screenshot taken after the state it
;;   names has settled, and the assembler holds it for a fixed duration at a
;;   fixed frame rate (and, for the GIF, a fixed palette).  Neither output
;;   carries a clock.
;; - *A record.*  Beside each output the script writes its SHA-256 and a manifest
;;   with the format, the cut, the scenes and their holds, the git commit, the
;;   config's hash, the window rectangle and the tool versions that made it.  A
;;   second run in the same pinned environment builds the same film from the same
;;   inputs; a font that shapes a glyph differently or a toolkit that fades a
;;   scrollbar at another moment can move a pixel, which is why the manifest
;;   records the hash instead of promising one.
;;
;; It needs `maak', `cargo', `ffmpeg' (with x11grab, the GIF filters and libx264),
;; `xdotool', a Guile that can load `(json)', and the pinned CEF distribution
;; `maak cef-fetch' fills.  Xvfb is preferred: it gives the window a display of
;; its own, and a machine that has no Xvfb is told so by name.
;;
;; The outputs are generated artifacts, so the defaults live under `reports/'
;; (which git ignores).  `--out resources/anansi-demo.gif' and `--video
;; resources/anansi-demo.mp4' are how a maintainer publishes them.

(use-modules (ice-9 format)
             (ice-9 ftw)
             (ice-9 popen)
             (ice-9 receive)
             (ice-9 textual-ports)
             (srfi srfi-1)
             (srfi srfi-13))

;; ====== Where the run keeps things ======

(define %root (getcwd))

(define %default-out "reports/demo-gif/anansi-demo.gif")
(define %default-video "reports/demo-gif/anansi-demo.mp4")
(define %default-work "reports/demo-gif")
(define %default-config "resources/demo/config.scm")

;; The private display: the window's page is 1280 by 800, the strip and the
;; bottom bar add their own rows, and the context menu of a prompt must not be
;; clipped.  1400 by 1200 is the size the window's own palette test uses.
(define %screen-width 1400)
(define %screen-height 1200)
(define %screen-depth 24)
(define %screen-dpi 96)

;; The window's page is 1280 by 800, and its strip and bottom bar add rows.  A
;; prompt adds ten rows and a preview, so the window is taller while one is
;; open; the film fixes it at the tallest height so every scene has the same
;; rectangle and the palette is never clipped.
(define %window-width 1280)
(define %window-height 1080)

;; The GIF is smaller than the window on purpose: a README embeds it, and 960
;; is wide enough to read a mode line without making a 20-second file enormous.
(define %default-gif-width 960)
(define %gif-width %default-gif-width)
(define %frame-rate 12)

;; The video is the other half of that trade: the window at its own width, a
;; frame rate that makes a still hold smoothly, and a quality that survives a
;; second encoding by whoever publishes it.  libx264's `slow' preset at CRF 17
;; is visually transparent on this material; the file is mostly one keyframe per
;; scene (1280x1080 of text), so it lands around six megabytes for the whole
;; sixty-second film, and a lower CRF would barely shrink it.
(define %video-width 1280)
(define %video-frame-rate 30)
(define %video-crf 17)

;; The long cut holds every scene a little longer than the short one, so a
;; viewer can read the state a scene names without the film turning into a
;; slideshow.  It is a third of a second and not a whole one: the film is
;; forty scenes and fast-paced, and a long cut is one scene after another, not
;; one longer scene after another.
(define %long-hold-extra 0.3)

;; A motion scene records its frames instead of taking a still: the wheel glides
;; a real page down while the display is recorded, one PNG per frame, and the
;; assembler plays them at this rate.  30 is the video's rate; a GIF samples
;; every other frame and still reads as motion.
(define %motion-frame-rate 30)

;; The sites the film visits.  They are stable, fast, text-heavy pages that look
;; like the web anansi is for: a news front page, an encyclopaedia article, a
;; project's own page and its distro's.  The film waits for each page's own
;; `finished' load, so a slow network slows the film down instead of breaking it,
;; and a run with no network refuses by name before it starts (see `require-web').
(define %site-news "https://news.ycombinator.com/")
(define %site-wiki "https://en.wikipedia.org/wiki/Guile_(programming_language)")
(define %site-srfi "https://srfi.schemers.org/")
(define %site-guix "https://guix.gnu.org/")
(define %site-example "https://example.org/")

;; The pages a run needs a network for, in the order the film visits them: asked
;; once at start-up so a machine without a network is a sentence, not a film
;; that stalls on its second scene.
(define %web-sites
  (list (cons 'news %site-news)
        (cons 'wiki %site-wiki)
        (cons 'srfi %site-srfi)
        (cons 'guix %site-guix)
        (cons 'example %site-example)))

;; How long a scene waits for its pixels after the state has been observed.
(define %settle-us 550000)

;; Timeouts, in microseconds, so a wedged build is a sentence and not a hang.
(define %startup-timeout-us 900000000)
(define %action-timeout-us 30000000)
(define %display-timeout-us 10000000)

;; ====== Small talk ======

(define (log-info format-string . arguments)
  (apply format (current-error-port)
         (string-append "demo-gif: " format-string "~%")
         arguments)
  (force-output (current-error-port)))

(define (die format-string . arguments)
  (apply format (current-error-port)
         (string-append "demo-gif: " format-string "~%")
         arguments)
  (force-output (current-error-port))
  (exit 1))

(define (exit-ok? status)
  (and status (status:exit-val status) (zero? (status:exit-val status))))

(define (quiet-system* . argv)
  "Run ARGV with stdout and stderr pointed at /dev/null, and return its status."
  (with-output-to-file "/dev/null"
    (lambda ()
      (with-error-to-file "/dev/null"
                          (lambda () (apply system* argv))))))

(define (capture-output argv)
  "Run ARGV and return three values: its status, its stdout and its stderr."
  (let ((error-file (format #f "/tmp/anansi-demo-gif-~a.err" (getpid))))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (with-error-to-file error-file
                            (lambda ()
                              (let* ((port (apply open-pipe* OPEN_READ argv))
                                     (text (get-string-all port))
                                     (status (close-pipe port))
                                     (error-text (if (file-exists? error-file)
                                                   (slurp error-file)
                                                   "")))
                                (values status text error-text)))))
      (lambda ()
        (when (file-exists? error-file) (delete-file error-file))))))

(define (slurp path)
  (call-with-input-file path
                        (lambda (port)
                          (set-port-encoding! port "UTF-8")
                          (get-string-all port))))

(define (write-file path text)
  (call-with-output-file path
                         (lambda (port)
                           (set-port-encoding! port "UTF-8")
                           (display text port))))

(define (make-directories path)
  (unless (file-exists? path)
    (let ((parent (dirname path)))
      (unless (string=? parent path) (make-directories parent)))
    (catch 'system-error
           (lambda () (mkdir path #o755))
           (lambda (key . arguments)
             (unless (file-exists? path) (apply throw key arguments))))))

(define (delete-tree path)
  (when (file-exists? path)
    (unless (exit-ok? (system* "rm" "-rf" path))
      (die "could not remove ~a" path))))

(define (absolute-path path)
  (if (string-prefix? "/" path) path (string-append %root "/" path)))

(define (path . components)
  (string-join components "/"))

(define (first-line text)
  (let ((newline (string-index text #\newline)))
    (if newline (substring text 0 newline) text)))

(define (non-empty-env name)
  (let ((value (getenv name)))
    (and value (not (string=? value "")) value)))

(define (which program)
  (let loop ((directories (string-split (or (getenv "PATH") "") #\:)))
    (if (null? directories)
      #f
      (let ((candidate
             (string-append (if (string=? (car directories) "")
                              "."
                              (car directories))
                            "/" program)))
        (if (and (file-exists? candidate) (access? candidate X_OK))
          candidate
          (loop (cdr directories)))))))

(define (require-program program)
  (or (which program)
    (die "~a is not on PATH; it is part of the demo GIF's environment" program)))

;; ====== Processes ======

(define %log-positions (make-hash-table))

(define (log-position log)
  (hash-ref %log-positions log 0))

(define (set-log-position! log position)
  (hash-set! %log-positions log position))

(define (spawn argv environment log)
  "Start ARGV with ENVIRONMENT, writing stdout and stderr to LOG.  Return its pid."
  (force-output)
  (let ((pid (primitive-fork)))
    (if (zero? pid)
      (begin
        (catch #t
               (lambda ()
                 (let ((null (open-fdes "/dev/null" O_RDONLY))
                       (out (open-fdes log
                                       (logior O_WRONLY O_CREAT O_TRUNC)
                                       #o644)))
                   (dup->fdes null 0)
                   (dup->fdes out 1)
                   (dup->fdes out 2)
                   (for-each (lambda (entry)
                               (if (cdr entry)
                                 (setenv (car entry) (cdr entry))
                                 (unsetenv (car entry))))
                             environment)
                   (apply execl (car argv) argv)))
               (lambda arguments
                 (format (current-error-port) "could not exec ~s: ~s~%"
                         argv arguments)
                 (exit 127))))
      pid)))

(define (wait-for-exit pid timeout-us)
  "Wait for PID, returning its status, or #f when TIMEOUT-US runs out."
  (let loop ((remaining timeout-us))
    (let ((result (waitpid pid WNOHANG)))
      (cond
        [(and result (not (zero? (car result)))) (cdr result)]
        [(<= remaining 0) #f]
        [else (usleep 100000) (loop (- remaining 100000))]))))

(define (terminate pid)
  (when pid
    (catch #t
           (lambda () (kill pid SIGTERM))
           (lambda arguments #f))
    (unless (wait-for-exit pid 5000000)
      (catch #t
             (lambda () (kill pid SIGKILL))
             (lambda arguments #f))
      (wait-for-exit pid 2000000))))

(define (log-tail log lines)
  (if (file-exists? log)
    (let* ((all (string-split (slurp log) #\newline))
           (tail (take-right all (min lines (length all)))))
      (string-join tail "\n"))
    "(no log)"))

(define (wait-for-marker log marker timeout-us)
  "Wait for MARKER in LOG, reading only text after the last match.

Waiting for a marker twice must wait for a second occurrence: the transcript
repeats `prompt \"Execute command\"' every time the palette opens, and a waiter
that matched the first one twice would film the wrong state."
  (let loop ((remaining timeout-us))
    (let* ((text (if (file-exists? log) (slurp log) ""))
           (start (min (log-position log) (string-length text)))
           (tail (substring text start))
           (index (string-contains tail marker)))
      (cond
        [index
          (set-log-position! log (+ start index (string-length marker)))
          #t]
        [(<= remaining 0) #f]
        [else (usleep 100000) (loop (- remaining 100000))]))))

(define (require-marker log marker what)
  (unless (wait-for-marker log marker %action-timeout-us)
    (die "~a did not arrive~%~a" what (log-tail log 30))))

;; ====== HTML pages ======

(define %styles
  (string-append
   "html { color-scheme: dark; scrollbar-width: none; }"
   "::-webkit-scrollbar { width: 0; height: 0; }"
   "body { margin: 0; padding: 34px 48px; background: #0f1014; color: #e7e7ea;"
   " font: 18px/1.55 'DejaVu Sans', 'Liberation Sans', sans-serif; }"
   ".eyebrow { margin: 0 0 8px; color: #8a8f98; font-size: 12px;"
   " letter-spacing: .18em; text-transform: uppercase; }"
   "h1 { margin: 0 0 6px; font-size: 34px; letter-spacing: -.01em; }"
   ".lede { margin: 0 0 24px; max-width: 76ch; color: #a9adb6; }"
   "pre { margin: 0; padding: 20px 24px; background: #16181e;"
   " border: 1px solid #2a2e38; border-radius: 10px; overflow: hidden;"
   " font: 16px/1.55 'DejaVu Sans Mono', 'Liberation Mono', monospace; }"
   ".code { color: #e7e7ea; }"
   ".comment { color: #7f8ea3; font-style: italic; }"
   ".action { position: absolute; top: 28px; right: 48px; width: 320px;"
   " height: 72px; display: flex; align-items: center; justify-content: center;"
   " border-radius: 8px; background: #f0c674; color: #0f1014; text-decoration: none;"
   " font: 600 15px/1.2 'DejaVu Sans', 'Liberation Sans', sans-serif; }"
   ".foot { margin-top: 18px; color: #7f838c; font-size: 13px; }"))

(define (html-escape text)
  (call-with-output-string
    (lambda (port)
      (string-for-each
       (lambda (character)
         (case character
           [(#\&) (display "&amp;" port)]
           [(#\<) (display "&lt;" port)]
           [(#\>) (display "&gt;" port)]
           [(#\") (display "&quot;" port)]
           [else (display character port)]))
       text))))

;; The demo's config is deliberately written with one comment per row, so a
;; line's first semicolon is the beginning of its comment.  A full Scheme high-
;; lighter belongs to an editor, not to a GIF generator; this is enough to make
;; the source readable on the page.
(define (highlight-line line)
  (let ((semicolon (string-index line #\;)))
    (string-append
     "<span class=\"code\">"
     (html-escape (if semicolon (substring line 0 semicolon) line))
     "</span>"
     (if semicolon
       (string-append "<span class=\"comment\">"
                      (html-escape (substring line semicolon))
                      "</span>")
       ""))))

(define (highlight-source source)
  (string-join (map highlight-line (string-split source #\newline)) "\n"))

(define (html-page title heading eyebrow lede body footer)
  (string-append
   "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\">"
   "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
   "<title>" (html-escape title) "</title>"
   "<style>" %styles "</style></head><body>"
   "<header><p class=\"eyebrow\">" (html-escape eyebrow) "</p>"
   "<h1>" (html-escape heading) "</h1>"
   "<p class=\"lede\">" (html-escape lede) "</p></header>"
   body
   "<p class=\"foot\">" (html-escape footer) "</p>"
   "</body></html>\n"))

(define (url-safe-character? character)
  (or (char-alphabetic? character)
    (char-numeric? character)
    (memv character '(#\- #\_ #\. #\~ #\/))))

(define (file-url path)
  (string-append
   "file://"
   (call-with-output-string
     (lambda (port)
       (string-for-each
        (lambda (character)
          (if (url-safe-character? character)
            (display character port)
            (display (string-upcase (format #f "%~2,'0X"
                                            (char->integer character)))
                     port)))
        path)))))

(define (render-config-page config page)
  (write-file
   page
   (html-page
    "anansi config.scm"
    "config.scm"
    "anansi / configuration"
    (string-append
     "The file the browser reads before it connects.  Every row is a setting"
     " name and a value; a row this file leaves out keeps the key table's default.")
    (string-append
     "<a class=\"action\" href=\"settings.html\" target=\"_blank\">"
     "Open the resolved settings in a new tab</a>"
     "<pre>" (highlight-source (slurp config)) "</pre>")
    "resources/demo/config.scm · read before the core connects")))

(define (settings-text config guile)
  (receive (status text error-text)
           (capture-output
            (list "env"
                  "-u" "WAYLAND_DISPLAY"
                  "-u" "XDG_SESSION_TYPE"
                  (string-append "ANANSI_CONFIG=" config)
                  (string-append "ANANSI_GUILE=" guile)
                  (string-append "LD_LIBRARY_PATH=" (path %root "target/debug"))
                  "GUILE_AUTO_COMPILE=0"
                  "LC_ALL=C.UTF-8"
                  "LANG=C.UTF-8"
                  (path %root "target/debug/anansi")
                  "--print-config"))
           (unless (exit-ok? status)
             (die "anansi --print-config refused the demo config~%~a" error-text))
           (string-trim-right text)))

(define (render-settings-page config page guile)
  (let* ((settings (settings-text config guile))
         (count (length (string-split settings #\newline))))
    (write-file
     page
     (html-page
      "anansi settings"
      "Resolved settings"
      "anansi / configuration"
      (string-append
       "The same file, read by `anansi --print-config'.  The exit status was"
       " zero, so the file has no findings: every row is a setting this build"
       " knows and a value it accepts.")
      (string-append "<pre><span class=\"code\">"
                     (html-escape settings)
                     "</span></pre>")
      (format #f "anansi --print-config · ~a settings · no findings" count)))))

;; ====== The machine the film needs ======

(define (program-can-load-json? program)
  (catch #t
         (lambda ()
           (exit-ok? (quiet-system* program "-c" "(use-modules (json))")))
         (lambda arguments #f)))

(define (core-interpreter)
  (let ((candidates
         (delete-duplicates
          (filter identity
                  (list (getenv "ANANSI_GUILE")
                        (which "guile")
                        "/usr/bin/guile")))))
    (or (find program-can-load-json? candidates)
      (die (string-append
            "no Guile on this machine can load (json), which the core needs;"
            " install guile-json or name an interpreter with ANANSI_GUILE")))))

(define (demo-engine)
  "The engine this film drives: ANANSI_ENGINE, defaulting to chromium.

The tree has two engines behind one window, and the film is about the browser
rather than about one of them: `ANANSI_ENGINE=webkit' films the WebKitGTK
engine, which needs no CEF distribution, and chromium is the default because it
is the 1.0 engine."
  (let ((name (or (non-empty-env "ANANSI_ENGINE") "chromium")))
    (if (member name '("chromium" "webkit"))
      name
      (die (string-append "ANANSI_ENGINE is " name
                          ", and the film drives chromium or webkit")))))

(define (cef-root)
  (let ((named (or (non-empty-env "ANANSI_CEF") (non-empty-env "CEF_PATH")))
        (standard (string-append (or (getenv "HOME") "") "/.cache/anansi/cef")))
    (define (distribution? root)
      (and (file-exists? root)
        (receive (status text error-text)
                 (capture-output (list "find" root "-maxdepth" "3"
                                       "-name" "libcef.so" "-print" "-quit"))
                 (and (exit-ok? status)
                   (not (string-null? (string-trim text)))))))
    (or (and named (distribution? named) named)
      (and (distribution? standard) standard)
      (die (string-append
            "no pinned CEF distribution is named, so there is no Chromium to film;"
            " set ANANSI_CEF, or run `maak cef-fetch' to fill ~/.cache/anansi/cef")))))

(define (site-answers? site)
  "Return #t when SITE answers an HTTP request with a success status.

The probe is one request with `curl' when the machine has it; a machine without
`curl' is taken at its word and the film's own load markers are what refuse."
  (let ((curl (which "curl")))
    (if curl
      (receive (status text error-text)
               (capture-output (list curl "-s" "-o" "/dev/null" "-m" "20"
                                     "-L" "-w" "%{http_code}" site))
               (and (exit-ok? status)
                 (let ((code (string-trim text)))
                   (and (>= (string-length code) 3)
                     (char=? (string-ref code 0) #\2)))))
      ;; No curl: no evidence either way, so the site is not refused here.
      #t)))

(define (require-web!)
  "Refuse before the film starts when a live site it visits does not answer.

The web scenes visit live pages, so a run that keeps one of them needs the
network.  The refusal names the site and the way out -- film the local scenes
with --feature -- because a film that stalls for thirty seconds per unreachable
page is a worse way to say the same thing."
  (let ((unreachable (filter (lambda (site) (not (site-answers? (cdr site))))
                             %web-sites)))
    (unless (null? unreachable)
      (die (string-append
            "the film's web scenes visit live sites and ~{~a~^, ~} did not answer"
            "~%  Film the local scenes alone with --feature (for example"
            " --feature devtools), or retry when the network is up")
           (map (lambda (site)
                  (string-append (symbol->string (car site)) " " (cdr site)))
                unreachable)))))

(define (prebuild engine root)
  "Build the launcher, host and window for ENGINE, and say what it built.

A film needs the binary the film runs: chromium's host links CEF, webkit's links
WebKitGTK, and the window is the same for both."
  (log-info "building the launcher, host and window (~a)" engine)
  (let ((status
         (if (string=? engine "webkit")
           (system* "env" "-u" "GUIX_LOCPATH"
                    "cargo" "build" "--locked"
                    "--features"
                    "anansi-host/webkit-runtime,anansi-engine-webkit/webkit-runtime"
                    "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
           (system* "env"
                    (string-append "CEF_PATH=" root)
                    "cargo" "build" "--locked"
                    "--features" "anansi-host/cef-runtime"
                    "--bins" "-p" "anansi-host" "-p" "anansi-chrome"))))
    (unless (exit-ok? status)
      (die (string-append
            "the build failed; run `maak window' to see the same error in a task"
            " that names the missing piece")))))

;; ====== The display ======

(define %display-pid #f)

(define (display-answers? display timeout-us)
  (setenv "DISPLAY" display)
  (let loop ((remaining timeout-us))
    (cond
      [(exit-ok? (quiet-system* "xdotool" "getdisplaygeometry")) #t]
      [(<= remaining 0) #f]
      [else (usleep 100000) (loop (- remaining 100000))])))

(define (free-display-number)
  (let loop ((number 160))
    (cond
      [(> number 199) #f]
      [(or (file-exists? (format #f "/tmp/.X11-unix/X~a" number))
         (file-exists? (format #f "/tmp/.X~a-lock" number)))
       (loop (1+ number))]
      [else number])))

(define (start-xvfb xvfb)
  (let ((number (free-display-number)))
    (unless number
      (die "no free X display number from :160 through :199"))
    (let* ((display (format #f ":~a" number))
           (log (path %work (format #f "xvfb-~a.log" number)))
           (pid (spawn (list xvfb display
                             "-screen" "0"
                             (format #f "~ax~ax~a" %screen-width %screen-height
                                     %screen-depth)
                             "-nolisten" "tcp"
                             "-noreset"
                             "-dpi" (number->string %screen-dpi))
                       '()
                       log)))
      (set! %display-pid pid)
      (unless (display-answers? display %display-timeout-us)
        (terminate pid)
        (die "Xvfb did not answer on ~a~%~a" display (log-tail log 30)))
      (log-info "private display ~a (~ax~a, ~a dpi)"
                display %screen-width %screen-height %screen-dpi)
      display)))

(define (start-display requested shared?)
  (cond
    [requested
      (unless (display-answers? requested %display-timeout-us)
        (die "the display ~a does not answer" requested))
      (log-info "using the display ~a named on the command line" requested)
      requested]
    [else
      (let ((xvfb (or (non-empty-env "ANANSI_GIF_XVFB") (which "Xvfb"))))
        (cond
          [xvfb (start-xvfb xvfb)]
          [(and shared? (non-empty-env "DISPLAY"))
           (let ((display (non-empty-env "DISPLAY")))
             (unless (display-answers? display %display-timeout-us)
               (die "the display ~a does not answer" display))
             (log-info (string-append
                        "reusing ~a because --allow-shared-display was given;"
                        " this run is not isolated from other windows")
                       display)
             display)]
          [else
            (die (string-append
                  "no Xvfb on PATH, so the film cannot have a display of its own;"
                  " install Xvfb, set ANANSI_GIF_XVFB to its program, name one with"
                  " --display, or pass --allow-shared-display to reuse $DISPLAY"))]))]))

(define (stop-display!)
  (when %display-pid
    (terminate %display-pid)
    (set! %display-pid #f)))

;; ====== The session, and the keys a person would press ======

(define %app-pid #f)
(define %app-log #f)
(define %app-status #f)

(define (start-app config root guile engine)
  (let ((log (path %work "window.log"))
        (gtk-settings (path %work "xdg-config/gtk-4.0/settings.ini")))
    (when (file-exists? log) (delete-file log))
    (set-log-position! log 0)
    (make-directories (path %work "xdg"))
    (chmod (path %work "xdg") #o700)
    ;; A blinking caret is a different pixel on every run, and the prompt is in
    ;; three of the film's scenes.  Turning the blink and the toolkit's
    ;; animations off is what lets two runs of this script produce the same
    ;; frames; the settings file is per-run, not a change to the user's desktop.
    (make-directories (dirname gtk-settings))
    (write-file gtk-settings
                "[Settings]\ngtk-cursor-blink=false\ngtk-enable-animations=false\n")
    (set! %app-pid
          (spawn (list (require-program "maak") "window")
                 (list (cons "ANANSI_GUILE" guile)
                       (cons "ANANSI_URL" "")
                       (cons "ANANSI_CONFIG" config)
                       (cons "ANANSI_ENGINE" engine)
                       (cons "ANANSI_CEF" (and (string=? engine "chromium") root))
                       (cons "CEF_PATH" (and (string=? engine "chromium") root))
                       (cons "LD_LIBRARY_PATH" (path %root "target/debug"))
                       (cons "XDG_RUNTIME_DIR" (path %work "xdg"))
                       (cons "XDG_CONFIG_HOME" (path %work "xdg-config"))
                       (cons "GDK_BACKEND" "x11")
                       (cons "GDK_SCALE" "1")
                       (cons "GDK_DPI_SCALE" "1")
                       (cons "GTK_A11Y" "none")
                       (cons "NO_AT_BRIDGE" "1")
                       ;; The host inherits the shell's session, and CEF picks
                       ;; Wayland when WAYLAND_DISPLAY names one.  The film's
                       ;; display is X11, so the session type and the Wayland
                       ;; name are removed rather than merely overridden.
                       (cons "WAYLAND_DISPLAY" #f)
                       (cons "XDG_SESSION_TYPE" #f)
                       (cons "LC_ALL" "C.UTF-8")
                       (cons "LANG" "C.UTF-8")
                       (cons "TZ" "UTC")
                       (cons "GUILE_AUTO_COMPILE" "0"))
                 log))
    (set! %app-log log)
    (set! %app-status #f)
    log))

(define (app-exited?)
  (cond
    [%app-status #t]
    [(not %app-pid) #t]
    [else
      (let ((result (waitpid %app-pid WNOHANG)))
        (and result
          (not (zero? (car result)))
          (begin (set! %app-status (cdr result)) #t)))]))

(define (stop-app!)
  (when %app-pid
    (unless %app-status (terminate %app-pid))
    (set! %app-pid #f)))

(define (quit-app!)
  "End the session through C-x C-c, the same chord a person uses.

The task's process is what the script started; killing it would leave the
launcher's children behind, and the window would close without the core's clean
`closed' path.  A session that does not answer the chord is terminated, so a
failed scene still cleans up."
  (when %app-pid
    (catch #t
           (lambda ()
             (send-keys "ctrl+x" "ctrl+c")
             (let ((status (wait-for-exit %app-pid 15000000)))
               (if status
                 (set! %app-status status)
                 (terminate %app-pid))))
           (lambda arguments
             (terminate %app-pid)))))

(define (xdotool . arguments)
  (let ((status (apply system* "xdotool" arguments)))
    (unless (exit-ok? status)
      (die "xdotool ~a failed" arguments))))

(define (find-window)
  "Return the chrome window's id, or #f.

The core names the window after the page with the application beside it
(`anansi — anansi', `Hacker News — anansi'), and before the first state arrives
it is still the bare application name, so both spellings are the chrome window."
  (receive (status text error-text)
           (capture-output (list "xdotool" "search" "--onlyvisible"
                                 "--name" "^(anansi|anansi .*)$"))
           (and (exit-ok? status)
             (pair? (string-tokenize text))
             (car (string-tokenize text)))))

(define (await-window)
  (log-info "waiting for the window (the first run builds first)")
  (let loop ((remaining %startup-timeout-us))
    (let ((window (find-window)))
      (cond
        [window window]
        [(app-exited?)
         (die "the session ended before a window appeared (status ~a)~%~a"
              %app-status (log-tail %app-log 40))]
        [(<= remaining 0)
         (die "no anansi window appeared~%~a" (log-tail %app-log 40))]
        [else (usleep 200000) (loop (- remaining 200000))]))))

(define (window-rectangle window)
  (receive (status text error-text)
           (capture-output (list "xdotool" "getwindowgeometry" "--shell" window))
           (unless (exit-ok? status)
             (die "could not read the window's geometry: ~a" error-text))
           (let loop ((lines (string-split text #\newline))
                      (x #f) (y #f) (width #f) (height #f))
             (cond
               [(null? lines)
                (unless (and x y width height)
                  (die "the window geometry did not name a rectangle: ~a" text))
                (list x y width height)]
               [(string-prefix? "X=" (car lines))
                (loop (cdr lines) (string->number (substring (car lines) 2))
                      y width height)]
               [(string-prefix? "Y=" (car lines))
                (loop (cdr lines) x (string->number (substring (car lines) 2))
                      width height)]
               [(string-prefix? "WIDTH=" (car lines))
                (loop (cdr lines) x y
                      (string->number (substring (car lines) 6)) height)]
               [(string-prefix? "HEIGHT=" (car lines))
                (loop (cdr lines) x y width
                      (string->number (substring (car lines) 7)))]
               [else (loop (cdr lines) x y width height)]))))

(define (focus-window window)
  (xdotool "windowraise" window)
  (xdotool "windowfocus" window)
  (xdotool "mousemove" "--window" window "100" "100"))

;; The chrome window the film drives.  Every key is sent after focusing it: an
;; engine may open a window of its own per view (WebKitGTK does), and a window
;; that takes the focus would otherwise swallow the next chord.
(define %chrome-window #f)

(define (focus-chrome)
  (when %chrome-window
    (xdotool "windowraise" %chrome-window)
    (xdotool "windowfocus" %chrome-window)))

(define (send-keys . keys)
  (focus-chrome)
  (apply xdotool (append (list "key" "--clearmodifiers" "--delay" "40") keys)))

;; 40 milliseconds a key, not 8: an incremental prompt forwards every keystroke
;; to the engine as it arrives, and a burst faster than the host's event loop
;; reaches the page out of order -- "Lisp" arrived as "Lpsi" and find answered
;; "no match" on the film's own scene.
(define (type-text text)
  (focus-chrome)
  ;; Give the toolkit a moment to finish processing the chord that opened the
  ;; prompt: the first characters of a burst sent in the same frame as Alt+x's
  ;; release were delivered while the modifier was still down and matched no
  ;; command (`tab-new' became `b-new' and the palette settled at zero rows).
  (usleep 100000)
  (xdotool "type" "--clearmodifiers" "--delay" "40" "--" text))

(define (open-url window url)
  "Open URL through `C-x C-f', typing it again when the prompt did not take it.

The prompt forwards every keystroke to its filter, and a burst the display was
busy on can arrive as a different address.  The prompt is closed and the
address typed again, up to three times, before the film gives up by name."
  (let loop ((attempts 3))
    (send-keys "ctrl+x" "ctrl+f")
    (require-marker %app-log "prompt \"Open URL or search\"" "the open prompt")
    (type-text url)
    (send-keys "Return")
    (cond
      [(wait-for-marker %app-log "navigate " 8000000) #t]
      [(> attempts 1)
       (log-info "the open prompt did not take ~a; typing it again" url)
       (send-keys "Escape")
       (settle)
       (loop (- attempts 1))]
      [else
        (die "the open prompt did not take ~a~%~a" url (log-tail %app-log 20))])))

;; A real secondary click with the pointer at (X, Y) in the chrome window.  The
;; engine turns the click on the page into view.context-menu and the core opens
;; the context menu at that point.
(define (right-click x y)
  (focus-chrome)
  (xdotool "mousemove" "--window" %chrome-window
           (number->string x) (number->string y))
  (xdotool "click" "3"))

;; A real primary click with the pointer at (X, Y) in the chrome window.  The
;; strip's history buttons are GTK labels with a click gesture of their own:
;; xdotool's pointer and button press is what a hand does, so the film clicks
;; the button the chrome drew rather than sending the `back' command by name.
(define (left-click x y)
  (focus-chrome)
  (xdotool "mousemove" "--window" %chrome-window
           (number->string x) (number->string y))
  (xdotool "click" "1"))

;; Where the clickable history buttons sit in the film's 1280x1080 window at
;; ui-scale 140, as `resources/demo/config.scm' places them.  `back-button
;; strip-start' is the first child of the strip row above the page, and
;; `forward-button mode-line-start' the first child of the mode line below it.
;; Both are the middle of the arrow's padded box in a row the chrome lays out,
;; so the points do not move with the page or with a tab's title.
(define %back-button-point (list 20 15))
(define %forward-button-point (list 24 1065))

(define (click-back-button)
  (left-click (car %back-button-point) (cadr %back-button-point)))

(define (click-forward-button)
  (left-click (car %forward-button-point) (cadr %forward-button-point)))

;; Move the pointer over a context-menu row, which is how a traditional menu
;; follows the mouse.  The popup opens at the pointer; its rows are about 20
;; points high, so the third row (Reload) sits just below the click.
(define (hover-pointer x y)
  (xdotool "mousemove" "--window" %chrome-window
           (number->string x) (number->string y)))

;; The ids of the visible top-level windows on the film's display.
(define (visible-windows)
  (receive (status text error-text)
           (capture-output (list "xdotool" "search" "--onlyvisible" "--name" "."))
           (if (exit-ok? status) (string-tokenize text) '())))

(define (window-title window)
  (receive (status text error-text)
           (capture-output (list "xdotool" "getwindowname" window))
           (if (exit-ok? status) (string-trim text) "")))

;; Wait for a new top-level window that was not open before a command ran.
(define (await-new-window before what)
  (let loop ((remaining %action-timeout-us))
    (let* ((fresh (filter (lambda (window)
                            (and (not (member window before))
                              (not (equal? window %chrome-window))))
                          (visible-windows))))
      (cond
        [(pair? fresh) (car fresh)]
        [(<= remaining 0)
         (die "~a opened no new window~%~a" what (log-tail %app-log 30))]
        [else (usleep 100000) (loop (- remaining 100000))]))))

;; ====== The scenes, the cuts and the features ======

;; The film is a table: an id, the line the manifest prints for it, how long the
;; short cut holds it, and the features it belongs to.  `film' below names only
;; the id, so a scene's title, its hold and the features it can be filmed for
;; live in one place -- which is what makes `--list', `--scenes' and `--feature'
;; facts about the film instead of a second list to keep in step.
;;
;; The ids are ordered the way the session plays them, because a scene's state is
;; built by the scenes before it: a later scene is captured after the session has
;; reached it, whichever scenes the run keeps.
(define %scene-table
  '((start "the start page: the chrome at rest" 1.6 (start))
    (web-news "news.ycombinator.com, fetched live" 1.4 (web))
    (web-scroll "the wheel glides a live page down" 2.1 (web))
    (nav-back "the strip's back button: one click returns to the start page" 1.6
              (web history))
    (nav-forward "the mode line's forward button: one click returns to the page" 1.6
                 (web history))
    (context-menu "right click on a live page: the pointer menu" 1.6
                  (context-menu web glass))
    (web-wiki "Wikipedia, in a child tab" 1.4 (web tabs))
    (web-find "find in page: \"Lisp\", counted by the engine" 1.4 (web find))
    (web-zoom "zoom: 160% on a real article" 1.2 (web zoom))
    (web-reader "reader mode: the article, quiet" 1.6 (web))
    (web-srfi "srfi.schemers.org, a third site" 1.4 (web tabs))
    (visit-tree "the visit tree, across three sites" 1.3 (web history))
    (tabs-cycle "C-x t o: walking the strip, page by page" 2.4 (tabs web))
    (tab-new "M-x tab-new: a live site in a tab of its own" 1.6 (tabs web))
    (which-key "which-key: what C-x leads to" 1.4 (which-key))
    (which-key-cx4 "which-key: the C-x 4 independent-buffer prefix" 1.4
                   (which-key buffers))
    (palette "M-x: every command, with its preview" 2.0 (palette))
    (palette-narrow "M-x: narrowed to the C-x 4 commands" 1.6 (palette buffers))
    (preset-prompt "M-x ui-preset: the shapes the session offers" 2.2 (preset))
    (preset-vertical "emacs-vertical: tabs down the left, inverse mode line" 2.2
                     (preset vertical tabs))
    (preset-glass "chrome-glass: browser chrome, frosted surfaces" 2.2
                  (preset glass))
    (glass-on "frosted glass at 50%: the page shows through the menu" 2.0 (glass))
    (glass-off "frosted glass off: the same menu, opaque" 1.6 (glass))
    (preset-back "emacs-vertical again: Emacs keys for what follows" 1.4 (preset))
    (config "the config file" 1.4 (config))
    (settings-tab "the resolved settings, in a child tab" 1.4 (config tabs))
    (split "C-x 2: one buffer in two panes" 1.6 (buffers))
    (independent "independent: a live page in the second pane, gold accent" 1.8
                 (buffers web))
    (focus "C-x o: the other pane takes the keyboard" 1.2 (buffers))
    (new-buffer "C-x 4 n: a fresh buffer in this pane" 1.4 (buffers))
    (switch-buffer "C-x 4 b: choose any buffer for this pane" 1.4 (buffers))
    (switch-buffer-done "a pane pointed at another tab's buffer" 1.6 (buffers))
    (open-url-new-buffer "open-url-new-buffer: any URL, its own buffer" 1.6
                         (buffers))
    (split-right "C-x 3: a split to the right" 1.6 (buffers))
    (split-nav "S-arrows: windmove walks the three panes" 3.0 (buffers))
    (tab-next "C-x t O: the tab that holds the config page" 1.4 (tabs))
    (reload-config "the config reloaded: light theme, glass, browser chrome" 1.8
                   (config))
    (reload-page "the parent tab, reloaded in the new layout" 1.4 (config))
    (context-menu-emacs "right click, emacs style: the Vertico prompt" 1.6
                        (context-menu))
    (second-tab "C-x t o: the settings tab, its three panes kept" 1.6
                (buffers tabs))
    (devtools-prompt "M-x devtools" 1.2 (devtools))
    (devtools "M-x devtools: Chrome DevTools for the page" 2.0 (devtools))))

;; The short cut: what a README embeds.  One scene per idea -- a real site
;; fetched live and glided down the page, the history buttons clicked back to
;; the start page and forward again, an encyclopaedia article made quiet by
;; reader mode, the tab strip walked, the which-key panel, the palette, a preset
;; applied and the frosted glass over a live page, two sites side by side, three
;; panes walked with the arrows, the reloaded config and Chrome DevTools --
;; because a short GIF is read in one glance and a second scene of the same idea
;; is a second without a new fact.
(define %short-cut
  '(start web-news web-scroll nav-back nav-forward context-menu web-wiki
          web-reader tabs-cycle which-key palette preset-prompt
          preset-vertical preset-glass glass-on split independent split-right
          split-nav reload-config devtools))

(define (all-scene-ids)
  "Every scene's id, in the order the session captures them."
  (map car %scene-table))

(define (scene-entry id)
  "The table entry for scene ID, or #f."
  (let ((row (assq id %scene-table)))
    (and row (cdr row))))

(define (scene-title id)
  (let ((entry (scene-entry id)))
    (if entry (car entry) (symbol->string id))))

(define (scene-hold id)
  (let ((entry (scene-entry id)))
    (if entry (cadr entry) 1.5)))

(define (scene-features id)
  (let ((entry (scene-entry id)))
    (if entry (caddr entry) '())))

(define (features)
  "Every feature a scene is tagged with, with the scenes it selects."
  (let* ((pairs
          (append-map
           (lambda (row)
             (map (lambda (feature) (cons feature (car row)))
                  (caddr (cdr row))))
           %scene-table))
         (names (sort (delete-duplicates (map car pairs))
                      (lambda (a b) (string<? (symbol->string a)
                                              (symbol->string b))))))
    (map (lambda (feature)
           (cons feature
                 (filter-map (lambda (pair)
                               (and (eq? (car pair) feature) (cdr pair)))
                             pairs)))
         names)))

(define (scene-ids-for-feature feature)
  "The scene ids tagged FEATURE, or #f when no scene carries it."
  (let ((scenes (filter (lambda (id) (memq feature (scene-features id)))
                        (all-scene-ids))))
    (and (pair? scenes) scenes)))

(define (parse-scene-list text)
  "Read a comma-separated list of scene ids, refusing an unknown one by name."
  (let ((parts (filter (lambda (part) (not (string-null? part)))
                       (map string-trim-both (string-split text #\,)))))
    (if (null? parts)
      (die "--scenes needs at least one scene id; --list names them")
      (map (lambda (part)
             (let ((id (string->symbol part)))
               (unless (scene-entry id)
                 (die "no scene is called ~a; --list names every scene" part))
               id))
           parts))))

;; ====== The film ======

(define %work #f)
(define %engine "chromium")
(define %display #f)
(define %window-rect #f)
(define %scenes '())
(define %core-guile #f)

;; What this run writes and keeps.  `%formats' is a list of `gif' and/or `video';
;; `%selection' is the list of scene ids --scenes or --feature named (every scene
;; when they named none); `%cut' is what --cut named, or #f when each output
;; takes its own cut (the GIF the short one, the video the long one);
;; `%selection-named?' says whether the scenes were chosen, which makes both
;; outputs play that selection; `%capture' is what the run has to keep for the
;; outputs it writes.
(define %formats '(gif video))
(define %selection '())
(define %selection-named? #f)
(define %cut #f)
(define %capture '())
(define %scene-count 0)

(define (settle)
  (usleep %settle-us))

(define (cut-ids cut)
  "The scene ids CUT plays, in film order."
  (cond
    [(eq? cut 'short) %short-cut]
    [(eq? cut 'long) (all-scene-ids)]
    [(eq? cut 'selection) %selection]
    [else (die "unknown cut ~s" cut)]))

(define (cut-hold cut id)
  "How long CUT holds scene ID, in seconds."
  (+ (scene-hold id) (if (eq? cut 'long) %long-hold-extra 0.0)))

(define (cut-for format)
  "The cut FORMAT's output plays this run.

An explicit --cut wins; a scene selection plays the same scenes in every
output; otherwise the GIF takes the short cut and the video the long one."
  (cond
    [%cut %cut]
    [%selection-named? 'selection]
    [(eq? format 'gif) 'short]
    [else 'long]))

(define (selection-for formats)
  "The scene ids the run has to capture for FORMATS, in film order."
  (let ((wanted (append-map (lambda (format) (cut-ids (cut-for format))) formats)))
    (filter (lambda (id) (memq id wanted)) (all-scene-ids))))

(define (scene id)
  "Capture scene ID when this run keeps it; return #t when it did.

The session plays every step either way: a scene's state is the one the scenes
before it built, so `--feature devtools' still types its way to the palette and
opens the page the panel is about.  What the selection changes is what is kept."
  (set! %scene-count (1+ %scene-count))
  (if (memq id %capture)
    (let* ((file (format #f "scene-~2,'0d-~a.png" %scene-count id))
           (destination (path %work file))
           (x (car %window-rect))
           (y (cadr %window-rect))
           (width (list-ref %window-rect 2))
           (height (list-ref %window-rect 3))
           (status
            (system* "ffmpeg" "-hide_banner" "-loglevel" "error" "-nostdin" "-y"
                     "-f" "x11grab"
                     "-draw_mouse" "0"
                     "-video_size" (format #f "~ax~a" width height)
                     "-i" (format #f "~a+~a,~a" %display x y)
                     "-frames:v" "1"
                     "-vf" "format=rgb24"
                     destination)))
      (unless (exit-ok? status)
        (die "could not capture scene ~a (~a)" %scene-count (scene-title id)))
      (set! %scenes (append %scenes (list (list file id 'still))))
      (log-info "scene ~a: ~a" %scene-count (scene-title id))
      #t)
    #f))

;; The scenes whose capture is a recording rather than a still: the wheel moves
;; a page while the display is recorded, the tab strip is walked, and the
;; windmove chords carry the focus ring across three panes, so the film shows the
;; host easing the scroll and the browser answering each key instead of a page
;; that has already jumped.
(define %motion-scenes '(web-scroll tabs-cycle split-nav))

;; One frame of a motion scene lasts this long, in seconds.
(define %motion-hold (/ 1.0 %motion-frame-rate))

(define (motion id seconds thunk)
  "Record scene ID for SECONDS while THUNK runs; return #t when it recorded.

The session plays THUNK either way -- a motion scene's page is the state the
scenes before it built -- and a run that does not keep the scene records
nothing.  The frames land in the work directory, one PNG per frame, and each is
appended to the film as its own entry, so the video plays the real motion and
the GIF samples it."
  (set! %scene-count (1+ %scene-count))
  (if (memq id %capture)
    (let* ((prefix (path %work (format #f "motion-~2,'0d-~a" %scene-count id)))
           (log (path %work (format #f "motion-~2,'0d.log" %scene-count)))
           (x (car %window-rect))
           (y (cadr %window-rect))
           (width (list-ref %window-rect 2))
           (height (list-ref %window-rect 3))
           (pid (spawn
                 ;; `spawn' execs the program it is given, so it is the path
                 ;; `which' found rather than the name.
                 (list (require-program "ffmpeg")
                       "-hide_banner" "-loglevel" "error" "-nostdin" "-y"
                       "-f" "x11grab"
                       "-draw_mouse" "0"
                       "-framerate" (number->string %motion-frame-rate)
                       "-video_size" (format #f "~ax~a" width height)
                       "-i" (format #f "~a+~a,~a" %display x y)
                       "-t" (number->string seconds)
                       "-vf" "format=rgb24"
                       (string-append prefix "-%04d.png"))
                 '()
                 log)))
      ;; ffmpeg takes a moment to open the display; the action starts after it
      ;; has, so the first frame is the page before it moves.
      (usleep 250000)
      (thunk)
      (let ((status (wait-for-exit pid 30000000)))
        (unless (and status (exit-ok? status))
          (die "the motion capture of ~a failed~%~a" (scene-title id) (log-tail log 10))))
      (let ((frames (sort (filter (lambda (file)
                                    (and (string-prefix? (basename prefix) (basename file))
                                      (string-suffix? ".png" file)))
                                  (directory-files %work))
                          string<?)))
        (when (null? frames)
          (die "the motion capture of ~a wrote no frames" (scene-title id)))
        (for-each (lambda (file)
                    (set! %scenes
                          (append %scenes (list (list (basename file) id 'frame)))))
                  frames)
        (log-info "scene ~a: ~a (~a frames at ~a fps)"
                  %scene-count (scene-title id) (length frames) %motion-frame-rate)
        #t))
    (begin (thunk) #f)))

;; The files in DIRECTORY, as names; a directory that does not exist is empty.
(define (directory-files directory)
  (catch 'system-error
         (lambda ()
           (let loop ((entries (scandir directory))
                      (out '()))
             (if (null? entries)
               out
               (loop (cdr entries)
                     (let ((name (car entries)))
                       (if (or (string=? name ".") (string=? name ".."))
                         out
                         (cons (path directory name) out)))))))
         (lambda arguments '())))

;; Rewrite one value in TEXT, refusing in a sentence when the row is not there.
(define (rewrite-value text needle replacement)
  (let ((at (string-contains text needle)))
    (unless at
      (die "the demo config has no ~a row to rewrite" needle))
    (string-append (substring text 0 at)
                   replacement
                   (substring text (+ at (string-length needle))))))

(define (rewrite-theme config)
  "Flip CONFIG's theme to light, keep the tab strip left and switch the context
menu to Emacs style.

The film edits the file the browser is running from -- that is the point of the
scene -- so the rows are rewritten in place rather than a second file swapped in.
The theme flip shows the face system restyling the chrome, the Emacs-style
context menu changes what the next right click opens, and the file's
`frosted-glass #t' turns the glass back on (the vertical preset in force has it
off), which shows the appearance rows reaching the window without a restart.
The strip-position row is rewritten to `left' because the file says
`horizontal': the strip the vertical preset put down the left stays there, so
the reload proves the file's rows are applied and not merely re-sent."
  (let* ((text (slurp config))
         (flipped (rewrite-value text "(theme 'dark)" "(theme 'light)"))
         (moved (rewrite-value flipped
                               "(strip-position 'horizontal)"
                               "(strip-position 'left)"))
         (menu (rewrite-value moved
                              "(context-menu 'traditional)"
                              "(context-menu 'emacs)")))
    (write-file config menu)
    menu))

(define (wants-web?)
  "Return #t when this run keeps a scene that visits a live site."
  (any (lambda (id) (memq 'web (scene-features id))) %capture))

;; ====== Typing into a prompt, and not trusting a burst of keys ======

;; The last line of LOG that contains NEEDLE, or #f.
(define (last-log-line log needle)
  (if (file-exists? log)
    (let loop ((lines (reverse (string-split (slurp log) #\newline))))
      (cond
        [(null? lines) #f]
        [(string-contains (car lines) needle) (car lines)]
        [else (loop (cdr lines))]))
    #f))

;; Whether the last snapshot of the prompt TITLE that the host applied shows
;; ROWS rows.  The host writes one `prompt "TITLE" with N rows' line per
;; snapshot, so the last one is the state on screen.
(define (prompt-shows? title rows)
  (let ((line (last-log-line %app-log (string-append "prompt \"" title "\" with "))))
    (and line (string-contains line (format #f "with ~a rows" rows)) #t)))

;; Type TEXT into the prompt TITLE, wait until the prompt shows ROWS rows and
;; leave it open, narrowed.  OPEN reopens the prompt when the text arrived
;; wrong; the prompt is already open the first time.
;;
;; This check is not ceremony.  A burst of keys the display was busy on can
;; arrive as a different line -- a dropped space, a mangled hyphen -- and a
;; palette that cannot read a command line shows *no* rows at all, so Return on
;; it runs nothing and a film that did not look would wait out its timeout on a
;; command that never ran.  The film met exactly that once ("tab-new
;; https://srfi.schemers.org/" typed as something no command matches) on a frame
;; the reader mode was still painting.  The text is typed again, up to three
;; times, and then the film gives up in a sentence with the transcript's tail.
(define (prompt-narrow title rows text open what)
  (let loop ((attempts 3))
    (type-text text)
    (usleep 250000)
    (cond
      [(prompt-shows? title rows) #t]
      [(> attempts 1)
       (log-info "~a: the ~a prompt did not take ~a; typing it again" what title text)
       (send-keys "Escape")
       (settle)
       (open)
       (loop (- attempts 1))]
      [else
        (die "~a: the ~a prompt did not take ~a~%~a"
             what title text (log-tail %app-log 20))])))

;; Type TEXT into the prompt TITLE, wait for ROWS rows and press Return.
(define (prompt-type title rows text open what)
  (prompt-narrow title rows text open what)
  (send-keys "Return"))

;; Open `M-x' and wait for its prompt.
(define (open-palette)
  (send-keys "alt+x")
  (require-marker %app-log "prompt \"Execute command\"" "the palette"))

;; Run the command line TEXT -- a command and its arguments -- from `M-x' and
;; wait for MARKER in the transcript.  WHAT names the command in a refusal.
;;
;; The words after the command's name are the answers its interactive spec asks
;; for (M1-02), so `set-chrome-opacity 50' and `tab-new <URL>' are one line
;; typed into the palette and one command on the wire.
(define (palette-run text marker what)
  (open-palette)
  (prompt-type "Execute command" 1 text open-palette what)
  (require-marker %app-log marker what))

;; Open `M-x ui-preset' and wait for its prompt.
(define (open-preset-prompt)
  (open-palette)
  (prompt-type "Execute command" 1 "ui-preset" open-palette "the preset prompt")
  (require-marker %app-log "prompt \"UI preset\"" "the preset prompt"))

;; Apply the UI preset NAME through `M-x ui-preset' and wait for the echo line
;; that names it.  The preset prompt lists every shape the session has; typing
;; the name narrows the list to it and Return applies it at once.
(define (choose-preset name)
  (open-preset-prompt)
  (prompt-type "UI preset" 1 name open-preset-prompt
               (string-append "the " name " preset"))
  (require-marker %app-log (string-append "ui preset: " name)
                  (string-append "the " name " preset")))

;; Open the `C-x 4 b' prompt, which lists every buffer any tab holds.
(define (open-switch-buffer)
  (send-keys "ctrl+x" "4" "b")
  (require-marker %app-log "command switch-buffer-here" "the switch-buffer-here command")
  (require-marker %app-log "prompt \"Switch buffer here\"" "the buffer prompt"))

;; Open URL in a new tab from the palette, and wait for its view.
;;
;; WHAT names the page in the refusal.  The palette is how a person opens a tab
;; with an address; the tab it makes is a child of the focused one, which is the
;; policy the demo config sets.
(define (tab-new window url what)
  (palette-run (string-append "tab-new " url) "view.create"
               (string-append "the new view for " what)))

;; Open the context menu at (X, Y) and put the pointer on its second row, which
;; is how a traditional menu follows the mouse.  The popup's rows are about 20
;; points high and it opens at the pointer, so the second row sits one row below
;; and 80 points right of the click.
(define (pointer-menu x y)
  (right-click x y)
  (require-marker %app-log "prompt \"Context menu\"" "the pointer menu")
  (settle)
  (hover-pointer (+ x 80) (+ y 54))
  (settle))

(define (film session)
  (set! %chrome-window (car session))
  (let ((window (car session))
        (config-page (cadr session))
        (config (caddr session))
        (settings-page (cadddr session)))
    (focus-window window)
    (settle)
    (scene 'start)

    ;; ---- The web, live --------------------------------------------------
    ;; The point of a browser is the pages it fetches, so the film visits real
    ;; sites over the network.  Every page waits for its own `finished' load:
    ;; a slow network slows the film down instead of breaking it, and the
    ;; manifest says the sites were live.  A run that keeps no web scene skips
    ;; this block and needs no network at all.
    (when (wants-web?)
      ;; Hacker News: a news front page, fetched live.
      (open-url window %site-news)
      (require-marker %app-log "finished https://news.ycombinator.com" "Hacker News")
      (settle)
      (scene 'web-news)

      ;; Motion: the wheel glides the front page down on the host's frame clock
      ;; (ADR-087) while the display is recorded, one frame per tick.
      (hover-pointer 640 520)
      (motion 'web-scroll 2.1
              (lambda ()
                (xdotool "click" "--repeat" "10" "--delay" "120" "5")))

      ;; The strip's clickable history buttons.  This tab walked from the start
      ;; page to Hacker News, so the visit tree has a parent to go back to: a
      ;; click on the strip's ← runs the core's `back' command through the same
      ;; route a key binding takes, and the page is the start page again.
      (click-back-button)
      (require-marker %app-log "command back" "the back button's command")
      (require-marker %app-log "anansi:start" "the start page the back button returned to")
      (settle)
      (scene 'nav-back)

      ;; The → at the head of the mode line is the other half: it runs `forward',
      ;; and the page the back button left is back on screen.
      (click-forward-button)
      (require-marker %app-log "command forward" "the forward button's command")
      (require-marker %app-log "finished https://news.ycombinator.com"
                      "the page the forward button returned to")
      (settle)
      (scene 'nav-forward)

      ;; A traditional right click, on a page full of links: the menu opens at
      ;; the pointer and the row under the mouse is selected.
      (pointer-menu 210 150)
      (scene 'context-menu)
      (send-keys "Escape")
      (settle)

      ;; An encyclopaedia article, in a child tab opened by name.
      (tab-new window %site-wiki "the Wikipedia article")
      (require-marker %app-log "finished https://en.wikipedia.org/wiki/" "the article")
      (settle)
      (scene 'web-wiki)

      ;; Find in page: the engine counts the matches and the mode line says
      ;; which one is current.  The query is waited for in the engine's own
      ;; order: an incremental find forwards each keystroke, and "Lisp" typed in
      ;; one burst reached the engine as "Lpsi" with no match at all.
      (let loop ((attempts 3))
        (send-keys "ctrl+s")
        (require-marker %app-log "prompt \"Find in page\"" "the find prompt")
        (type-text "Lisp")
        (cond
          [(wait-for-marker %app-log "find \"Lisp\"" 5000000) #t]
          [(> attempts 1)
           (log-info "the find prompt did not take Lisp; typing it again")
           (send-keys "Escape")
           (settle)
           (loop (- attempts 1))]
          [else
            (die "the find prompt did not take Lisp~%~a" (log-tail %app-log 20))]))
      (require-marker %app-log "view.find-changed" "the find report")
      (settle)
      (scene 'web-find)
      (send-keys "Escape")
      (settle)

      ;; Zoom: the page drawn at 160%, not a different page.
      (palette-run "zoom 1.6" "zoom 1.6" "the zoom request")
      (settle)
      (scene 'web-zoom)
      (palette-run "zoom 1.0" "zoom 1" "the zoom reset")
      (settle)

      ;; Reader mode: the article's own text in a quiet column.  The mode has no
      ;; event of its own to wait for -- its script restyles the page the moment
      ;; the bundle lands -- so the scene gives it a moment longer before the
      ;; capture.
      (open-palette)
      (prompt-type "Execute command" 1 "reader-toggle" open-palette "the reader toggle")
      (usleep 900000)
      (settle)
      (scene 'web-reader)

      ;; A third site, in a tab of its own.
      (tab-new window %site-srfi "the SRFI site")
      (require-marker %app-log "finished https://srfi.schemers.org" "srfi.schemers.org")
      (settle)
      (scene 'web-srfi)

      ;; The visit tree: four pages across three sites and the moves between
      ;; them, as rows below the page.
      (send-keys "ctrl+x" "h")
      (require-marker %app-log "command visit-tree" "the visit-tree command")
      (require-marker %app-log "chrome.rows with" "the echo rows")
      (settle)
      (scene 'visit-tree)

      ;; The tab strip: three live sites are three tabs.  The chord walks the
      ;; strip and the page follows, recorded so the active row and the page
      ;; move together.
      (motion 'tabs-cycle 2.4
              (lambda ()
                (send-keys "ctrl+x" "t" "o")
                (require-marker %app-log "command tab-next" "the first tab switch")
                (usleep 450000)
                (send-keys "ctrl+x" "t" "o")
                (require-marker %app-log "command tab-next" "the second tab switch")
                (usleep 450000)
                (send-keys "ctrl+x" "t" "o")
                (require-marker %app-log "command tab-next" "the third tab switch")
                (usleep 300000)))

      ;; A tab of its own, opened by M-x with the URL on the same line: the
      ;; palette reads the words after the command's name as its argument.
      (palette-run (string-append "tab-new " %site-guix) "view.create"
                   "the new tab's view")
      (require-marker %app-log "finished https://guix.gnu.org"
                      "guix.gnu.org in the new tab")
      (settle)
      (scene 'tab-new))

    ;; ---- The keys, the palette, the config --------------------------------
    ;; which-key: the prefix is held past the compiled delay, so the panel of
    ;; what C-x can lead to is on screen for a moment.
    (send-keys "ctrl+x")
    (usleep 950000)
    (settle)
    (scene 'which-key)
    (send-keys "Escape")
    (settle)

    ;; which-key under the C-x 4 prefix: the three independent-buffer commands
    ;; appear once the prefix has been held past the compiled delay.
    (send-keys "ctrl+x")
    (usleep 180000)
    (send-keys "4")
    (usleep 950000)
    (settle)
    (scene 'which-key-cx4)
    (send-keys "Escape")
    (settle)

    ;; The palette: open it, film it, narrow it, film it.
    (open-palette)
    (settle)
    (scene 'palette)
    (prompt-narrow "Execute command" 3 "C-x 4" open-palette "the narrowed palette")
    (settle)
    (scene 'palette-narrow)
    (send-keys "Escape")
    (settle)

    ;; ---- The shapes the browser takes: presets and the glass --------------
    ;; M-x ui-preset lists the shapes the session has -- each preset with the
    ;; rows it would set, the one in force marked `current' and last, and a
    ;; preview of what it is for -- and Return applies one at once.
    (open-preset-prompt)
    (settle)
    (scene 'preset-prompt)

    ;; emacs-vertical: the strip moves down the left, twenty columns wide, and
    ;; the Emacs interface draws its inverse mode line.  The keys stay Emacs's,
    ;; so every chord that follows still works.
    (prompt-type "UI preset" 1 "emacs-vertical" open-preset-prompt "the vertical preset")
    (require-marker %app-log "ui preset: emacs-vertical" "the vertical preset")
    (settle)
    (scene 'preset-vertical)

    ;; chrome-glass: CUA keys, the browser interface, the strip back on top and
    ;; frosted surfaces on the chrome.
    (choose-preset "chrome-glass")
    (settle)
    (scene 'preset-glass)

    ;; The glass at 50% opacity and a 24px blur, over a live page: the pointer
    ;; menu's surface is translucent and the page shows through it.
    (palette-run "set-chrome-opacity 50" "chrome opacity: 50%" "the opacity command")
    (palette-run "set-blur 24" "blur: 24px" "the blur command")
    (pointer-menu 700 520)
    (scene 'glass-on)
    (send-keys "Escape")
    (settle)

    ;; The same menu with the glass off: opaque surfaces, the same page, the
    ;; same rows.  The contrast is the point of the pair.
    (palette-run "toggle-frosted-glass" "frosted glass: off" "the glass toggle")
    (pointer-menu 700 520)
    (scene 'glass-off)
    (send-keys "Escape")
    (settle)

    ;; Back to Emacs keys for the rest of the film: the vertical preset again,
    ;; which leaves the strip down the left and the glass off.
    (choose-preset "emacs-vertical")
    (settle)
    (scene 'preset-back)

    ;; The config file, rendered by the browser itself.
    (open-url window (file-url config-page))
    (require-marker %app-log "\"anansi config.scm\"" "the config page's title")
    (settle)
    (scene 'config)

    ;; The resolved settings open in a child tab, by the command a person would
    ;; type.  `tab-new' takes a URL, and the policy the config sets makes the new
    ;; tab a child of the one it came from.
    (tab-new window (file-url settings-page) "the settings page")
    (require-marker %app-log "\"anansi settings\"" "the settings page's title")
    (require-marker %app-log "tab.strip revision" "the two-row tab strip")
    (settle)
    (scene 'settings-tab)

    ;; A split on the settings buffer: both panes show the same buffer first
    ;; (`split-buffer same`), so the two views draw one page and the ring is the
    ;; neutral focus ring.
    (send-keys "ctrl+x" "2")
    (require-marker %app-log "command split-window-below" "the split command")
    (settle)
    (scene 'split)

    ;; Move focus to the new pane and navigate it to a live site.  The buffer is
    ;; shared, so the core forks a new buffer for the focused pane: the top pane
    ;; keeps the settings and the bottom shows guix.gnu.org, and the window
    ;; draws the split with the gold accent because the pages differ.
    (send-keys "ctrl+x" "o")
    (require-marker %app-log "command other-window" "the focus move")
    (settle)
    (open-url window %site-guix)
    (require-marker %app-log "finished https://guix.gnu.org" "guix.gnu.org")
    (settle)
    (scene 'independent)

    ;; Focus back to the top pane: the accent stays and the ring is stronger there.
    (send-keys "ctrl+x" "o")
    (require-marker %app-log "command other-window" "the focus move back")
    (settle)
    (scene 'focus)

    ;; new-buffer (C-x 4 n): a fresh start buffer in the focused pane, the other
    ;; pane keeping its own page.
    (send-keys "ctrl+x" "4" "n")
    (require-marker %app-log "command new-buffer" "the new-buffer command")
    (require-marker %app-log "view.load-changed" "the fresh buffer's start page")
    (settle)
    (scene 'new-buffer)

    ;; switch-buffer-here (C-x 4 b): the prompt lists every buffer any tab holds;
    ;; choosing the parent tab's config buffer points this pane at it, so one
    ;; buffer is shown in two tabs while the other pane keeps guix.gnu.org.
    (open-switch-buffer)
    (settle)
    (scene 'switch-buffer)
    (prompt-type "Switch buffer here" 1 "config" open-switch-buffer
                 "the config buffer")
    (require-marker %app-log "navigate " "the chosen buffer's navigation")
    (require-marker %app-log "\"anansi config.scm\"" "the config page in the pane")
    (settle)
    (scene 'switch-buffer-done)

    ;; open-url-new-buffer from M-x, with the URL on the same line: a new buffer
    ;; for the URL in the focused pane, while the parent tab's config buffer is
    ;; left exactly as it was.
    (palette-run (string-append "open-url-new-buffer " %site-example)
                 "finished https://example.org" "example.org")
    (settle)
    (scene 'open-url-new-buffer)

    ;; C-x 3: the focused pane splits to the right, so one buffer is drawn in
    ;; two side-by-side panes and the page in the other pane stays where it was.
    (send-keys "ctrl+x" "3")
    (require-marker %app-log "command split-window-right" "the split-right command")
    (require-marker %app-log "view.create" "the new pane's view")
    (settle)
    (scene 'split-right)

    ;; The windmove chords: Shift plus an arrow moves focus to the nearest pane
    ;; in that direction and does not wrap.  Recorded, so the focus ring is seen
    ;; walking all three panes: right to the new pane, down to the page below,
    ;; left (nothing there, so the focus stays) and up again.
    (motion 'split-nav 3.0
            (lambda ()
              (send-keys "shift+Right")
              (require-marker %app-log "command windmove-right" "the windmove right")
              (usleep 450000)
              (send-keys "shift+Down")
              (require-marker %app-log "command windmove-down" "the windmove down")
              (usleep 450000)
              (send-keys "shift+Left")
              (require-marker %app-log "command windmove-left" "the windmove left")
              (usleep 450000)
              (send-keys "shift+Up")
              (require-marker %app-log "command windmove-up" "the windmove up")
              (usleep 350000)))

    ;; Back to the tab that holds the config page, which is the previous tab in
    ;; strip order (its parent), so the reload below reloads a page the film
    ;; knows by name.  It is reached through M-x: the chord C-x t O is spelled
    ;; with a bare upper-case O in the keymap and the window sends a shifted
    ;; letter as S-O, so the chord does not match a real Shift-o in this tree.
    (palette-run "tab-previous" "tab.strip revision" "the tab switch")
    (settle)
    (scene 'tab-next)

    ;; The file is edited under the running browser and reloaded: the chrome's
    ;; theme goes from dark to light, the Emacs interface gives way to the quiet
    ;; browser bar, the glass the vertical preset had off turns on, and the
    ;; right-click menu becomes the Emacs + Vertico prompt.  The window does not
    ;; disappear.
    (rewrite-theme config)
    (render-config-page config config-page)
    (palette-run "reload-config" "chrome reloaded" "the config reload")
    (settle)
    (scene 'reload-config)
    (send-keys "g")
    (require-marker %app-log "view.command" "the reload request")
    (require-marker %app-log "\"anansi config.scm\"" "the reloaded config page")
    (settle)
    (scene 'reload-page)

    ;; The reloaded config sets context-menu to emacs: the same right click now
    ;; opens the Vertico-style bottom prompt instead of a pointer-anchored menu.
    (right-click 700 520)
    (require-marker %app-log "prompt \"Context menu\"" "the emacs-style context prompt")
    (settle)
    (scene 'context-menu-emacs)
    (send-keys "Escape")
    (settle)

    ;; The next tab in the strip is the settings tab the film split: its three
    ;; panes, their buffers and their pages are exactly as they were left across
    ;; the switch and the reload, because its frame was never thrown away.
    (send-keys "ctrl+x" "t" "o")
    (require-marker %app-log "command tab-next" "the return to the split tab")
    (require-marker %app-log "tab.strip revision" "the switched strip")
    (settle)
    (scene 'second-tab)

    ;; Chrome DevTools: M-x devtools opens CEF's native DevTools window for the
    ;; focused page.  Film the palette with devtools typed, then bring the new
    ;; DevTools window to the front and size it to the frame the film captures.
    (open-palette)
    (prompt-narrow "Execute command" 1 "devtools" open-palette "the devtools prompt")
    (settle)
    (scene 'devtools-prompt)
    (let ((before (visible-windows)))
      (send-keys "Return")
      (require-marker %app-log "view.command" "the devtools request")
      (let ((devtools (await-new-window before "M-x devtools")))
        (log-info "devtools window ~a: ~a" devtools (window-title devtools))
        (xdotool "windowsize" devtools
                 (number->string %window-width)
                 (number->string %window-height))
        (xdotool "windowmove" devtools "0" "0")
        (xdotool "windowraise" devtools)
        (xdotool "windowfocus" devtools)
        (usleep 2500000)
        (settle)
        (scene 'devtools)))))

(define (run-ffmpeg . arguments)
  (let ((status (apply system* "ffmpeg"
                       (append (list "-hide_banner" "-loglevel" "error"
                                     "-nostdin" "-y")
                               arguments))))
    (unless (exit-ok? status)
      (die "ffmpeg failed: ~a" arguments))))

(define (concat-quote path)
  (string-append
   "'"
   (call-with-output-string
     (lambda (port)
       (string-for-each
        (lambda (character)
          (if (char=? character #\')
            (display "'\\''" port)
            (display character port)))
        path)))
   "'"))

(define (played-scenes cut)
  "The captured scenes CUT plays, as (file id hold) in film order.

A still holds for the cut's duration; a motion frame holds for one frame, so
CUT's holds decide how long a page is shown and never how fast it moves."
  (let ((ids (cut-ids cut)))
    (filter-map (lambda (captured)
                  (let ((id (cadr captured)))
                    (and (memq id ids)
                      (list (car captured)
                            id
                            (if (eq? (caddr captured) 'frame)
                              %motion-hold
                              (cut-hold cut id))))))
                %scenes)))

(define (played-scene-ids cut)
  "The scene ids CUT plays, each once, in film order."
  (delete-duplicates (map cadr (played-scenes cut))))

(define (captured-scene-ids)
  "The scene ids this run kept, each once, in film order."
  (delete-duplicates (map cadr %scenes)))

(define (write-concat name played)
  "Write a concat list of PLAYED into NAME and return its path.

A frame the list names and the work directory does not have is a sentence before
ffmpeg sees it: ffmpeg's concat demuxer skips what it cannot open and writes a
shorter film, which would be a silent gap rather than a failure.

The last file is repeated without a duration: ffmpeg's concat demuxer holds the
file before it for the stated duration, so without the repeat the closing scene
would be dropped by some players."
  (for-each (lambda (scene)
              (unless (file-exists? (path %work (car scene)))
                (die "the film names ~a, which is not in ~a" (car scene) %work)))
            played)
  (let ((file (path %work name))
        (last-file (car (last played))))
    (write-file
     file
     (string-append
      (string-join
       (map (lambda (scene)
              (format #f "file ~a~%duration ~a~%"
                      (concat-quote (path %work (car scene)))
                      (caddr scene)))
            played)
       "")
      (format #f "file ~a~%" (concat-quote (path %work last-file)))))
    file))

(define (assemble-gif out cut)
  "Write the GIF of CUT's captured scenes to OUT: 960 wide, 12 fps, one palette."
  (let* ((played (played-scenes cut))
         (concat (write-concat "frames-gif.txt" played))
         (palette (path %work "palette.png"))
         (scale (format #f "scale=~a:-2:flags=lanczos" %gif-width))
         (rate (format #f "fps=~a" %frame-rate)))
    (run-ffmpeg "-f" "concat" "-safe" "0" "-i" concat
                "-vf" (string-append rate "," scale ",palettegen=stats_mode=diff")
                palette)
    (run-ffmpeg "-f" "concat" "-safe" "0" "-i" concat
                "-i" palette
                "-lavfi"
                (string-append "[0:v]" rate "," scale
                               "[x];[x][1:v]paletteuse=dither=bayer:"
                               "bayer_scale=5:diff_mode=rectangle")
                "-loop" "0"
                out)))

(define (assemble-video out cut)
  "Write the H.264 video of CUT's captured scenes to OUT.

The window at its own width and 30 frames a second, cropped to even dimensions
for yuv420p, encoded with libx264's slow preset at CRF 17 and with the moov atom
first so a browser can start playing before the file is downloaded.  A held
still costs almost nothing after its keyframe, so the quality can be pushed
without making the file heavy."
  (let* ((played (played-scenes cut))
         (concat (write-concat "frames-video.txt" played))
         (filters (format #f "fps=~a,scale=~a:-2:flags=lanczos,format=yuv420p"
                          %video-frame-rate %video-width)))
    (run-ffmpeg "-f" "concat" "-safe" "0" "-i" concat
                "-vf" filters
                "-c:v" "libx264"
                "-preset" "slow"
                "-crf" (number->string %video-crf)
                "-g" (number->string %video-frame-rate)
                "-pix_fmt" "yuv420p"
                "-movflags" "+faststart"
                out)))

;; ====== The record beside the film ======

(define (sha256-file path)
  (if (which "sha256sum")
    (receive (status text error-text)
             (capture-output (list "sha256sum" path))
             (and (exit-ok? status) (car (string-tokenize text))))
    #f))

(define (git-value arguments)
  (if (which "git")
    (receive (status text error-text)
             (capture-output (append (list "git" "-C" %root) arguments))
             (and (exit-ok? status) (string-trim text)))
    "unknown"))

(define (tool-version label argv)
  (receive (status text error-text)
           (capture-output argv)
           (if (exit-ok? status)
             (string-append label ": " (first-line text))
             (string-append label ": unavailable"))))

(define (display-path path)
  (let ((prefix (string-append %root "/")))
    (if (string-prefix? prefix path)
      (substring path (string-length prefix))
      path)))

;; The scenes an output plays as the manifest prints them: one numbered line per
;; scene with its title, the hold this cut gives it and, for a motion scene, how
;; many frames it plays.  A motion scene is many entries of the same id in a row
;; (one per recorded frame); they are one line, because they are one scene.
(define (film-table cut)
  (let loop ((rest (played-scenes cut)) (index 1) (out '()))
    (if (null? rest)
      (apply string-append (reverse out))
      (let* ((id (cadr (car rest)))
             (group (take-while (lambda (entry) (eq? (cadr entry) id)) rest))
             (hold (reduce + 0.0 (map caddr group)))
             (frames (length group))
             (motion? (memq id %motion-scenes)))
        (loop (drop rest frames)
              (+ index 1)
              (cons (format #f "  scene ~2,'0d  ~a (~,1fs)~a~%"
                            index
                            (scene-title id)
                            hold
                            (if motion?
                              (format #f ", ~a frames" frames)
                              ""))
                    out))))))

(define (selection-line)
  "The scenes the run kept, of every scene the session played."
  (if %selection-named?
    (format #f "~a of ~a (selected: ~{~a~^, ~})"
            (length (captured-scene-ids))
            %scene-count
            (map symbol->string %selection))
    (format #f "~a of ~a" (length (captured-scene-ids)) %scene-count)))

(define (write-manifest out output-format cut label)
  "Write OUT's manifest and SHA-256: what was filmed, how, and with what.

OUTPUT-FORMAT is the symbol `gif' or `video' and is not called `format' because
the manifest prints with `format'.  CUT is what `played-scenes' plays and LABEL
is how the manifest names it -- `short', `long', `selection' or a feature."
  (let* ((played (played-scenes cut))
         (hash (sha256-file out))
         (size (stat:size (stat out)))
         (total (reduce + 0 (map caddr played)))
         (dirty (git-value (list "status" "--porcelain")))
         (kind (if (eq? output-format 'gif) "gif" "video"))
         (parameters
          (if (eq? output-format 'gif)
            (string-append
             "frame-rate: " (number->string %frame-rate) "\n"
             "gif-width: " (number->string %gif-width) "\n"
             "gif-palette: per-film, from the film's own colours\n")
            (string-append
             "codec: h264 (libx264, mp4)\n"
             "frame-rate: " (number->string %video-frame-rate) "\n"
             "video-width: " (number->string %video-width) "\n"
             "video-crf: " (number->string %video-crf) "\n")))
         (manifest
          (string-append
           "anansi demo " kind "\n"
           "================\n"
           "output: " (display-path out) "\n"
           "sha256: " (or hash "unavailable") "\n"
           "bytes: " (number->string size) "\n"
           "format: " kind "\n"
           "cut: " label "\n"
           "scenes: " (number->string (length (played-scene-ids cut))) "\n"
           "captured: " (selection-line) "\n"
           "duration-seconds: " (format #f "~,1f" total) "\n"
           "speed: " (number->string %motion-frame-rate) " fps motion frames\n"
           "film:\n"
           (film-table cut)
           (format #f "  (frames are kept under ~a)~%" (display-path %work))
           "engine: " %engine "\n"
           parameters
           "window: " (format #f "~ax~a+~a,~a"
                              (list-ref %window-rect 2)
                              (list-ref %window-rect 3)
                              (car %window-rect)
                              (cadr %window-rect)) "\n"
           "display: " %display "\n"
           "network: " (if (any (lambda (id) (memq 'web (scene-features id)))
                                (played-scene-ids cut))
                         (string-append "live pages: "
                                        (string-join (map cdr %web-sites) " "))
                         "none (no web scene plays in this cut)") "\n"
           "script: " (display-path (path %root "scripts/demo-gif.scm")) "\n"
           "script-sha256: " (or (sha256-file (path %root "scripts/demo-gif.scm"))
                               "unavailable") "\n"
           "config: " (display-path (path %work "config.scm")) "\n"
           "config-sha256: " (or (sha256-file (path %work "config.scm"))
                               "unavailable") "\n"
           "git-commit: " (git-value (list "rev-parse" "HEAD")) "\n"
           "git-status: " (if (string-null? (or dirty "")) "clean" "dirty") "\n"
           "tools:\n"
           (tool-version "  guile (core)"
                         (list (or %core-guile "guile") "--version")) "\n"
           (tool-version "  maak" (list "maak" "--version")) "\n"
           (tool-version "  ffmpeg" (list "ffmpeg" "-version")) "\n"
           (tool-version "  xdotool" (list "xdotool" "version")) "\n"
           "  xvfb: " (or (non-empty-env "ANANSI_GIF_XVFB")
                        (which "Xvfb") "shared display") "\n")))
    (write-file (string-append out ".manifest.txt") manifest)
    (when hash
      (write-file (string-append out ".sha256")
                  (string-append hash "  " (basename out) "\n")))))

;; ====== The command line ======

(define (usage)
  (display
   (string-append
    "usage: guile scripts/demo-gif.scm [options]\n"
    "\n"
    "  --format gif|video|both  what to write (default both)\n"
    "  --out FILE            write the GIF to FILE\n"
    "                        (default " %default-out ")\n"
    "  --video FILE          write the video to FILE\n"
    "                        (default " %default-video ")\n"
    "  --by-feature DIR      write one GIF per feature into DIR, for the docs\n"
    "  --gif-width N         the GIF's pixel width (default " %default-gif-width ")\n"
    "  --cut short|long      the cut every output plays (default: the GIF takes\n"
    "                        the short cut, the video the long one)\n"
    "  --scenes ID,ID,...    film only these scenes; --list names them\n"
    "  --feature NAME        film only the scenes of one feature; --list names them\n"
    "  --list                print the scenes, the features and the cuts, then exit\n"
    "  --work DIR            keep scenes and logs under DIR\n"
    "                        (default " %default-work ")\n"
    "  --config FILE         the Scheme config the film shows\n"
    "                        (default " %default-config ")\n"
    "  --display DISPLAY     film on DISPLAY instead of starting Xvfb\n"
    "  --allow-shared-display reuse $DISPLAY when no Xvfb is installed\n"
    "  --help                show this text\n"
    "\n"
    "The web scenes visit live sites (news.ycombinator.com, the Wikipedia\n"
    "article on GNU Guile, srfi.schemers.org, guix.gnu.org, example.org), so a\n"
    "run needs the network.  The\n"
    "script checks them at start-up and refuses by name when one does not answer;\n"
    "`--scenes' or `--feature' film the local scenes without a network at all.\n" "\n"
    "ANANSI_ENGINE picks the engine: chromium (the default) needs the pinned\n"
    "CEF distribution, webkit needs WebKitGTK 6.0 and no CEF.\n"
    "ANANSI_FILM_FORMAT, ANANSI_FILM_SCENES and ANANSI_FILM_FEATURE are the same\n"
    "choices as --format, --scenes and --feature, for a maak task that takes no\n"
    "arguments of its own (ANANSI_FILM_FEATURE=devtools maak gif).\n"
    "\n"
    "The script needs maak, cargo, ffmpeg (with x11grab, the GIF filters and\n"
    "libx264), xdotool and a Guile with guile-json.  Xvfb is preferred and is\n"
    "required for an isolated, repeatable run.\n")))

(define (print-list)
  "Print the scene table, the features and the cuts, then return."
  (display "scenes:\n")
  (for-each (lambda (row)
              (format #t "  ~20a ~,1fs ~a ~{~a~^ ~}~%"
                      (car row)
                      (cadr (cdr row))
                      (if (memq (car row) %motion-scenes) " motion" " still ")
                      (map symbol->string (caddr (cdr row)))))
            %scene-table)
  (display "\nfeatures:\n")
  (for-each (lambda (feature)
              (format #t "  ~20a ~{~a~^, ~}~%"
                      (car feature)
                      (map symbol->string (cdr feature))))
            (features))
  (display "\ncuts:\n")
  (format #t "  ~20a ~a scenes, ~,1fs: ~{~a~^, ~}~%"
          "short"
          (length %short-cut)
          (reduce + 0.0 (map (lambda (id) (cut-hold 'short id)) %short-cut))
          (map symbol->string %short-cut))
  (format #t "  ~20a ~a scenes, ~,1fs: every scene, each held ~as longer~%"
          "long"
          (length (all-scene-ids))
          (reduce + 0.0 (map (lambda (id) (cut-hold 'long id)) (all-scene-ids)))
          %long-hold-extra)
  (display "\nformats: gif (the short cut by default), video (the long cut by default)\n"))

(define %value-options
  '("--format" "--out" "--video" "--by-feature" "--gif-width" "--cut"
    "--scenes" "--feature" "--work" "--config" "--display"))

(define (default-options)
  (list (cons 'format (or (non-empty-env "ANANSI_FILM_FORMAT") "both"))
        (cons 'scenes (non-empty-env "ANANSI_FILM_SCENES"))
        (cons 'feature (non-empty-env "ANANSI_FILM_FEATURE"))
        (cons 'cut #f)
        (cons 'out %default-out)
        (cons 'video %default-video)
        (cons 'by-feature #f)
        (cons 'gif-width %default-gif-width)
        (cons 'work %default-work)
        (cons 'config %default-config)
        (cons 'display #f)
        (cons 'shared? #f)
        (cons 'list? #f)))

(define (opt options key) (cdr (assq key options)))

(define (with-option options key value)
  (acons key value (alist-delete key options eq?)))

(define (parse-arguments arguments)
  (let loop ((rest arguments)
             (options (default-options)))
    (cond
      [(null? rest) options]
      [(string=? (car rest) "--help") (usage) (exit 0)]
      [(string=? (car rest) "--list") (loop (cdr rest) (with-option options 'list? #t))]
      [(string=? (car rest) "--allow-shared-display")
       (loop (cdr rest) (with-option options 'shared? #t))]
      [(member (car rest) %value-options)
       (unless (pair? (cdr rest)) (die "~a needs a value" (car rest)))
       (let ((key (string->symbol (string-drop (car rest) 2))))
         (loop (cddr rest) (with-option options key (cadr rest))))]
      [else (die "unknown argument ~s; --help lists the options" (car rest))])))

(define (parse-formats text)
  "Read --format: gif, video or both."
  (cond
    [(string=? text "gif") '(gif)]
    [(string=? text "video") '(video)]
    [(string=? text "both") '(gif video)]
    [else (die "--format is ~a; it is gif, video or both" text)]))

(define (parse-cut text)
  "Read --cut: short or long, when the run names one."
  (cond
    [(not text) #f]
    [(string=? text "short") 'short]
    [(string=? text "long") 'long]
    [else (die "--cut is ~a; it is short or long" text)]))

(define (resolve-selection options)
  "Return two values: the scene ids to keep and whether they were chosen.

--scenes and --feature name them two ways and are refused together; with neither
the run keeps every scene, because the long cut plays them all."
  (let ((scenes (opt options 'scenes))
        (feature (opt options 'feature)))
    (cond
      [(and scenes feature)
       (die (string-append "--scenes and --feature name the scenes two ways;"
                           " choose one (--list names them)"))]
      [scenes (values (parse-scene-list scenes) #t)]
      [feature
        (let* ((name (string->symbol feature))
               (ids (scene-ids-for-feature name)))
          (unless ids
            (die "no feature is called ~a; --list names every feature" feature))
          (values ids #t))]
      [else (values (all-scene-ids) #f)])))

;; ====== Main ======

(define (parse-width value)
  "Read --gif-width: a positive whole number of pixels, from a string or a number."
  (let ((width (if (string? value) (string->number value) value)))
    (if (and width (integer? width) (> width 0))
      width
      (die "--gif-width is ~a; it is a whole number of pixels" value))))

(define (main arguments)
  (let* ((options (parse-arguments arguments)))
    (when (opt options 'list?)
      (print-list)
      (exit 0))
    (let* ((by-feature (opt options 'by-feature))
           (formats (if by-feature '(gif) (parse-formats (opt options 'format))))
           (cut (parse-cut (opt options 'cut)))
           (out (absolute-path (opt options 'out)))
           (video-out (absolute-path (opt options 'video)))
           (feature-dir (and by-feature (absolute-path by-feature)))
           (work (absolute-path (opt options 'work)))
           (config-source (absolute-path (opt options 'config)))
           (requested-display (opt options 'display))
           (shared? (opt options 'shared?))
           (selection (if by-feature
                        (list (all-scene-ids) #f)
                        (call-with-values
                          (lambda () (resolve-selection options))
                          list))))
      (set! %gif-width (parse-width (opt options 'gif-width)))
      (set! %formats formats)
      (set! %cut cut)
      (set! %selection-named? (cadr selection))
      (set! %selection (car selection))
      ;; A by-feature run films the whole session so every feature's GIF comes
      ;; out of one capture; everything else keeps what its outputs play.
      (set! %capture (if by-feature (all-scene-ids) (selection-for formats)))
      (log-info "~a; scenes: ~a"
                (if by-feature
                  (format #f "one GIF per feature into ~a" feature-dir)
                  (format #f "format: ~{~a~^ + ~}; cut: ~a"
                          formats
                          (if cut
                            (symbol->string cut)
                            (if (cadr selection)
                              "selection"
                              "short GIF, long video"))))
                (if (cadr selection)
                  (format #f "~a of ~a selected"
                          (length %capture)
                          (length %selection))
                  (format #f "~a captured" (length %capture))))
      (unless (pair? %capture)
        (die "this run would capture no scene; --list names them"))
      (unless (file-exists? config-source)
        (die "the config file ~a does not exist" config-source))
      (require-program "maak")
      (require-program "cargo")
      (require-program "ffmpeg")
      (require-program "xdotool")
      (when (wants-web?)
        (log-info "checking the sites the web scenes visit")
        (require-web!))
      (let* ((guile (core-interpreter))
             (engine (demo-engine))
             (root (and (string=? engine "chromium") (cef-root)))
             (config (path work "config.scm"))
             (config-page (path work "config.html"))
             (settings-page (path work "settings.html")))
        (set! %core-guile guile)
        (set! %engine engine)
        (set! %work work)
        (delete-tree work)
        (make-directories work)
        (when (memq 'gif formats) (make-directories (dirname out)))
        (when (memq 'video formats) (make-directories (dirname video-out)))
        (when feature-dir (make-directories feature-dir))
        ;; `maak window' names these two directories itself, so a demo run
        ;; clears them rather than inherit a profile or a socket from an
        ;; earlier session.
        (delete-tree (path %root "reports/window/cache"))
        (delete-tree (path %root "reports/window/runtime"))
        (write-file config (slurp config-source))
        (prebuild engine root)
        (render-config-page config config-page)
        (render-settings-page config settings-page guile)
        (log-info "config: ~a" config)
        (let ((display (start-display requested-display shared?)))
          (set! %display display)
          (set! %window-rect #f)
          (set! %scenes '())
          (set! %scene-count 0)
          (start-app config root guile engine)
          (dynamic-wind
            (lambda () #t)
            (lambda ()
              (let ((window (await-window)))
                (require-marker %app-log "showing the start page"
                                "the start page")
                (usleep 1500000)
                (xdotool "windowsize" window
                         (number->string %window-width)
                         (number->string %window-height))
                (usleep 1000000)
                (let ((rectangle (window-rectangle window)))
                  (set! %window-rect rectangle)
                  (log-info "window ~a at ~ax~a+~a,~a"
                            window
                            (list-ref rectangle 2)
                            (list-ref rectangle 3)
                            (car rectangle)
                            (cadr rectangle)))
                (film (list window config-page config settings-page))
                (quit-app!)
                (if feature-dir
                  (for-each
                   (lambda (feature)
                     (let ((name (symbol->string (car feature)))
                           (file (path feature-dir
                                       (string-append (symbol->string (car feature))
                                                      ".gif"))))
                       ;; `cut-ids' of a selection is %selection and its holds
                       ;; are the short ones, so a feature's GIF is its scenes
                       ;; in film order at the scene table's own pace.
                       (set! %selection (cdr feature))
                       (set! %selection-named? #t)
                       (assemble-gif file 'selection)
                       (write-manifest file 'gif 'selection (format #f "feature ~a" name))
                       (log-info "wrote ~a (~a scenes)"
                                 file
                                 (length (cdr feature)))))
                   (features))
                  (for-each
                   (lambda (format)
                     (let* ((file (if (eq? format 'gif) out video-out))
                            (output-cut (cut-for format))
                            (label (if (eq? output-cut 'selection)
                                     "selection"
                                     (symbol->string output-cut))))
                       (if (eq? format 'gif)
                         (assemble-gif file output-cut)
                         (assemble-video file output-cut))
                       (write-manifest file format output-cut label)
                       (log-info "wrote ~a (~a scenes, ~a)"
                                 file
                                 (length (played-scene-ids output-cut))
                                 (if (which "sha256sum")
                                   (string-append "sha256 "
                                                  (sha256-file file))
                                   "no sha256sum"))))
                   formats))
                (when (or %selection-named? by-feature)
                  (log-info (string-append "captured ~a of ~a scenes; the"
                                           " rest were played to reach them")
                            (length (captured-scene-ids))
                            %scene-count))))
            (lambda ()
              (stop-app!)
              (stop-display!)))))
      0)))

(exit (main (cdr (command-line))))
