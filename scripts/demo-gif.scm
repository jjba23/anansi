;; anansi -- the reproducible demo GIF
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Film `maak window' and write one GIF.  The film is about tabs, buffers and the
;; layout they make together: the start page, the which-key panel under a held
;; prefix (C-x and the independent-buffer prefix C-x 4), the M-x palette and its
;; narrowing to the three new buffer commands, the config file, the settings it
;; resolves to in a child tab, a split of one buffer, a navigation that forks a
;; new buffer so the other pane keeps its page (and the gold accent the window
;; draws for a split whose panes show different pages), moving focus, `new-buffer',
;; `switch-buffer-here' pointing a pane at another tab's buffer,
;; `open-url-new-buffer', a zoom, the visit tree, find in page, the config edited
;; and reloaded under the running browser -- the chrome's theme flips from dark
;; to light, the strip moves left and the right-click menu changes from a
;; traditional pointer-anchored menu to the Emacs+Vertico bottom prompt -- and
;; the second tab's independent panes kept across the switch, followed by Chrome
;; DevTools opened with M-x devtools.
;;
;;   guile scripts/demo-gif.scm [--out FILE] [--work DIR] [--config FILE]
;;                              [--display DISPLAY] [--allow-shared-display]
;;
;; What makes it reproducible, in the sense this tree uses the word:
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
;;   fixed frame rate and palette.  The GIF carries no clock.
;; - *A record.*  Beside the GIF the script writes its SHA-256 and a manifest
;;   with the git commit, the config's hash, the window rectangle and the tool
;;   versions that made it.  A second run in the same pinned environment builds
;;   the same film from the same inputs; a font that shapes a glyph differently
;;   or a toolkit that fades a scrollbar at another moment can move a pixel,
;;   which is why the manifest records the hash instead of promising one.
;;
;; It needs `maak', `cargo', `ffmpeg' (with x11grab and the GIF filters),
;; `xdotool', a Guile that can load `(json)', and the pinned CEF distribution
;; `maak cef-fetch' fills.  Xvfb is preferred: it gives the window a display of
;; its own, and a machine that has no Xvfb is told so by name.
;;
;; The output is a generated artifact, so the default lives under `reports/'
;; (which git ignores).  `--out resources/anansi-demo.gif' is how a maintainer
;; publishes one.

(use-modules (ice-9 format)
             (ice-9 popen)
             (ice-9 receive)
             (ice-9 textual-ports)
             (srfi srfi-1)
             (srfi srfi-13))

;; ====== Where the run keeps things ======

(define %root (getcwd))

(define %default-out "reports/demo-gif/anansi-demo.gif")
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
(define %gif-width 960)
(define %frame-rate 12)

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

;; The page the film opens in an independent pane: the keys that split a pane,
;; move focus and give a pane its own buffer, plus the `split-buffer` row.  It is
;; a local file like the two configuration pages, so nothing in the film needs a
;; network, and its heading is deliberately unlike the config and settings pages
;; so the accent that marks two different pages in a split is unmistakable.
(define %keys-source
  (string-append
   ";; a pane's buffer is its own once you move it\n"
   "C-x 2      split the focused pane below\n"
   "C-x 3      split the focused pane to the right\n"
   "C-x o      move focus to the next pane\n"
   "C-x 4 n    a fresh buffer in this pane\n"
   "C-x 4 f    open a URL in a new buffer here\n"
   "C-x 4 b    point this pane at any buffer\n"
   "\n"
   ";; split-buffer: same (default) or independent\n"
   "(anansi! 'split-buffer 'independent)\n"
   "\n"
   ";; navigating away from a shared buffer forks a new one\n"
   ";; and panes showing different buffers wear the gold accent"))

(define (render-keys-page page)
  (write-file
   page
   (html-page
    "anansi: independent buffers"
    "Independent buffers"
    "anansi / tabs & buffers"
    (string-append
     "Tabs and buffers are independent: any pane of any tab can hold any buffer."
     " Split a pane and navigate one side, and the other keeps the page it was"
     " reading; the window highlights a split whose panes show different pages.")
    (string-append "<pre>" (highlight-source %keys-source) "</pre>")
    "resources/demo/config.scm · the independent-buffer film")))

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
  (receive (status text error-text)
           (capture-output (list "xdotool" "search" "--onlyvisible" "--name" "^anansi$"))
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

(define (type-text text)
  (focus-chrome)
  (xdotool "type" "--clearmodifiers" "--delay" "8" "--" text))

(define (open-url window url)
  (send-keys "ctrl+x" "ctrl+f")
  (require-marker %app-log "prompt \"Open URL or search\"" "the open prompt")
  (type-text url)
  (send-keys "Return")
  (require-marker %app-log "navigate " "the navigation"))

;; A real secondary click with the pointer at (X, Y) in the chrome window.  The
;; engine turns the click on the page into view.context-menu and the core opens
;; the context menu at that point.
(define (right-click x y)
  (focus-chrome)
  (xdotool "mousemove" "--window" %chrome-window
           (number->string x) (number->string y))
  (xdotool "click" "3"))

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

;; ====== The film ======

(define %work #f)
(define %engine "chromium")
(define %display #f)
(define %window-rect #f)
(define %scenes '())
(define %core-guile #f)

(define (settle)
  (usleep %settle-us))

(define (capture-scene name duration)
  (let* ((index (1+ (length %scenes)))
         (file (format #f "scene-~2,'0d.png" index))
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
      (die "could not capture scene ~a (~a)" index name))
    (set! %scenes (append %scenes (list (list file name duration))))
    (log-info "scene ~a: ~a (~as)" index name duration)))

;; Rewrite one value in TEXT, refusing in a sentence when the row is not there.
(define (rewrite-value text needle replacement)
  (let ((at (string-contains text needle)))
    (unless at
      (die "the demo config has no ~a row to rewrite" needle))
    (string-append (substring text 0 at)
                   replacement
                   (substring text (+ at (string-length needle))))))

(define (rewrite-theme config)
  "Flip CONFIG's theme to light, move the tab strip left and switch the context menu
to Emacs style.

The film edits the file the browser is running from -- that is the point of the
scene -- so all three rows are rewritten in place rather than a second file
swapped in.  The theme flip shows the face system restyling the chrome, the
strip move shows the new layout event placing the same tabs beside the page, and
the context-menu change makes the next right click open the bottom Vertico prompt."
  (let* ((text (slurp config))
         (flipped (rewrite-value text "'theme 'dark" "'theme 'light"))
         (moved (rewrite-value flipped
                               "(anansi! 'strip-position 'horizontal)"
                               "(anansi! 'strip-position 'left)"))
         (menu (rewrite-value moved
                              "(anansi! 'context-menu 'traditional)"
                              "(anansi! 'context-menu 'emacs)")))
    (write-file config menu)
    menu))

(define (film session)
  (set! %chrome-window (car session))
  (let ((window (car session))
        (config-page (cadr session))
        (config (caddr session))
        (settings-page (cadddr session))
        (keys-page (car (cddddr session))))
    (focus-window window)
    (settle)
    (capture-scene "the start page" 2.0)

    ;; which-key: the prefix is held past the compiled delay, so the panel of what
    ;; C-x can lead to is on screen for a moment.
    (send-keys "ctrl+x")
    (usleep 950000)
    (settle)
    (capture-scene "which-key: what C-x leads to" 1.6)
    (send-keys "Escape")
    (settle)

    ;; which-key under the new C-x 4 prefix: the three independent-buffer commands
    ;; appear once the prefix has been held past the compiled delay.  The prefix is
    ;; extended before the first panel is due, so the film shows C-x 4's panel.
    (send-keys "ctrl+x")
    (usleep 180000)
    (send-keys "4")
    (usleep 950000)
    (settle)
    (capture-scene "which-key: the C-x 4 independent-buffer prefix" 1.8)
    (send-keys "Escape")
    (settle)

    ;; The palette: open it, film it, narrow it, film it.
    (send-keys "alt+x")
    (require-marker %app-log "prompt \"Execute command\"" "the M-x palette")
    (settle)
    (capture-scene "M-x, every command" 1.2)
    (type-text "C-x 4")
    (require-marker %app-log "prompt \"Execute command\" with 3 rows"
                    "the narrowed palette")
    (settle)
    (capture-scene "M-x, narrowed to the independent-buffer commands" 1.6)
    (send-keys "Escape")
    (settle)

    ;; The config file, rendered by the browser itself.
    (open-url window (file-url config-page))
    (require-marker %app-log "\"anansi config.scm\"" "the config page's title")
    (settle)
    (capture-scene "the config file" 1.9)

    ;; A traditional right-click menu: the default context-menu row opens the
    ;; menu at the pointer over the page, and moving the mouse onto Reload
    ;; moves the selection there.  Escape closes it without running a row.
    (right-click 430 430)
    (require-marker %app-log "prompt \"Context menu\"" "the traditional context menu")
    (settle)
    (hover-pointer 510 484)
    (settle)
    (capture-scene "right click: a traditional menu at the pointer" 1.9)
    (send-keys "Escape")
    (settle)

    ;; The resolved settings open in a child tab, by the command a person would
    ;; type.  `tab-new' takes a URL, and the policy the config sets makes the new
    ;; tab a child of the one it came from.  (The page's own button does the same
    ;; with a mouse; a click is a coordinate, and the page area sits at a different
    ;; place in the window under each engine, so the film drives the keyboard.)
    (send-keys "alt+x")
    (require-marker %app-log "prompt \"Execute command\"" "the palette for tab-new")
    (type-text (string-append "tab-new " (file-url settings-page)))
    (send-keys "Return")
    (require-marker %app-log "view.create" "the child tab's view")
    (require-marker %app-log "\"anansi settings\"" "the settings page's title")
    (require-marker %app-log "tab.strip revision" "the two-row tab strip")
    (settle)
    (capture-scene "the settings, in a child tab" 1.9)

    ;; A split on the settings buffer: both panes show the same buffer first
    ;; (`split-buffer same`), so the two views draw one page and the ring is the
    ;; neutral focus ring.
    (send-keys "ctrl+x" "2")
    (require-marker %app-log "command split-window-below" "the split command")
    (settle)
    (capture-scene "a split: one buffer in two panes" 1.5)

    ;; Move focus to the new pane and navigate it away.  The buffer is shared, so
    ;; the core forks a new buffer for the focused pane: the top pane keeps the
    ;; settings and the bottom shows the keys page.  Two different buffers make
    ;; the window draw the split with the gold accent.
    (send-keys "ctrl+x" "o")
    (require-marker %app-log "command other-window" "the focus move")
    (settle)
    (open-url window (file-url keys-page))
    (require-marker %app-log "\"anansi: independent buffers\"" "the keys page's title")
    (settle)
    (capture-scene "independent: navigating forked a new buffer" 2.2)

    ;; Focus back to the top pane: the accent stays and the ring is stronger there.
    (send-keys "ctrl+x" "o")
    (require-marker %app-log "command other-window" "the focus move back")
    (settle)
    (capture-scene "C-x o: the other pane has the keyboard" 1.4)

    ;; new-buffer (C-x 4 n): a fresh start buffer in the focused pane, the other
    ;; pane keeping its own page.
    (send-keys "ctrl+x" "4" "n")
    (require-marker %app-log "command new-buffer" "the new-buffer command")
    (require-marker %app-log "view.load-changed" "the fresh buffer's start page")
    (settle)
    (capture-scene "C-x 4 n: a fresh buffer in this pane" 1.8)

    ;; switch-buffer-here (C-x 4 b): the prompt lists every buffer any tab holds;
    ;; choosing the parent tab's config buffer points this pane at it, so one
    ;; buffer is shown in two tabs while the other pane keeps the keys page.
    (send-keys "ctrl+x" "4" "b")
    (require-marker %app-log "command switch-buffer-here" "the switch-buffer-here command")
    (require-marker %app-log "prompt \"Switch buffer here\"" "the buffer prompt")
    (settle)
    (capture-scene "C-x 4 b: choose any buffer for this pane" 1.8)
    (type-text "config")
    (settle)
    (send-keys "Return")
    (require-marker %app-log "navigate " "the chosen buffer's navigation")
    (require-marker %app-log "\"anansi config.scm\"" "the config page in the pane")
    (settle)
    (capture-scene "a pane pointed at another tab's buffer" 1.9)

    ;; open-url-new-buffer from M-x, with the URL on the same line: a new buffer
    ;; for the settings page in the focused pane, while the parent tab's config
    ;; buffer is left exactly as it was.
    (send-keys "alt+x")
    (require-marker %app-log "prompt \"Execute command\"" "the palette for open-url-new-buffer")
    (type-text (string-append "open-url-new-buffer " (file-url settings-page)))
    (send-keys "Return")
    (require-marker %app-log "\"anansi settings\"" "the new buffer's settings page")
    (settle)
    (capture-scene "open-url-new-buffer: a URL in a new buffer" 1.9)

    ;; Zoom, which is the page drawn at 160% and not a different page.
    (send-keys "alt+x")
    (require-marker %app-log "prompt \"Execute command\"" "the palette for zoom")
    (type-text "zoom 1.6")
    (send-keys "Return")
    (require-marker %app-log "zoom 1.6" "the zoom request")
    (settle)
    (capture-scene "zoom, 160%" 1.4)
    ;; Back to the page's own size, so the scenes after this one read at 100%.
    (send-keys "alt+x")
    (require-marker %app-log "prompt \"Execute command\"" "the palette for the reset")
    (type-text "zoom 1.0")
    (send-keys "Return")
    ;; The core parses 1.0 as the number 1 and sends it as `zoom 1', which is the
    ;; factor the engine is asked for.
    (require-marker %app-log "zoom 1" "the zoom reset")
    (settle)

    ;; The visit tree as echo rows below the page.
    (send-keys "ctrl+x" "h")
    (require-marker %app-log "command visit-tree" "the visit-tree command")
    (require-marker %app-log "chrome.rows with" "the echo rows")
    (settle)
    (capture-scene "the visit tree" 1.5)

    ;; Find in page, with the settings page's own theme row as the query.
    (send-keys "ctrl+s")
    (require-marker %app-log "prompt \"Find in page\"" "the find prompt")
    (type-text "theme")
    (require-marker %app-log "view.find-changed" "the find report")
    (settle)
    (capture-scene "find in page" 1.5)
    (send-keys "Escape")
    (settle)

    ;; Back to the parent tab, whose strip row is now the inactive one.
    (send-keys "ctrl+x" "t" "o")
    (require-marker %app-log "command tab-next" "the tab switch")
    (require-marker %app-log "tab.strip revision" "the switched strip")
    (settle)

    ;; The file is edited under the running browser and reloaded: the chrome's
    ;; theme goes from dark to light, the tab strip moves to the left of the
    ;; page, and the page -- reloaded after it -- shows the rows that did it.
    ;; The window does not disappear.
    (rewrite-theme config)
    (render-config-page config config-page)
    (send-keys "alt+x")
    (require-marker %app-log "prompt \"Execute command\"" "the palette for reload-config")
    (type-text "reload-config")
    (send-keys "Return")
    ;; The core answers a reload by naming the file it read, which is the marker a
    ;; film can hold on to: the command's own name is not in the log for a command
    ;; chosen from M-x.
    (require-marker %app-log "chrome reloaded" "the config reload")
    (settle)
    (capture-scene "the config reloaded: light theme, strip left" 2.0)
    (send-keys "g")
    (require-marker %app-log "view.command" "the reload request")
    (require-marker %app-log "\"anansi config.scm\"" "the reloaded config page")
    (settle)
    (capture-scene "the parent tab, reloaded in the new layout" 1.7)

    ;; The reloaded config sets context-menu to emacs: the same right click now
    ;; opens the Vertico-style bottom prompt instead of a pointer-anchored menu.
    (right-click 700 520)
    (require-marker %app-log "prompt \"Context menu\"" "the emacs-style context prompt")
    (settle)
    (capture-scene "right click, emacs style: the Vertico prompt" 1.9)
    (send-keys "Escape")
    (settle)

    ;; The second tab kept both of its independent panes, their buffers and their
    ;; pages across the switch and the reload: its frame was never thrown away.
    (send-keys "ctrl+x" "t" "o")
    (require-marker %app-log "command tab-next" "the return to the second tab")
    (require-marker %app-log "tab.strip revision" "the switched strip")
    (settle)
    (capture-scene "the second tab's independent buffers, kept" 2.0)

    ;; Chrome DevTools: M-x devtools opens CEF's native DevTools window for the
    ;; focused page.  Film the palette with devtools typed, then bring the new
    ;; DevTools window to the front and size it to the frame the GIF films.
    (send-keys "alt+x")
    (require-marker %app-log "prompt \"Execute command\"" "the palette for devtools")
    (type-text "devtools")
    (settle)
    (capture-scene "M-x devtools" 1.4)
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
        (capture-scene "M-x devtools: Chrome DevTools for the page" 2.5)))))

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

(define (assemble-gif out)
  (let* ((concat (path %work "frames.txt"))
         (palette (path %work "palette.png"))
         (scale (format #f "scale=~a:-2:flags=lanczos" %gif-width))
         (rate (format #f "fps=~a" %frame-rate))
         (last-file (car (last %scenes))))
    (write-file
     concat
     (string-append
      (string-join
       (map (lambda (scene)
              (format #f "file ~a~%duration ~a~%"
                      (concat-quote (path %work (car scene)))
                      (caddr scene)))
            %scenes)
       "")
      (format #f "file ~a~%" (concat-quote (path %work last-file)))))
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

;; The film's scenes as the manifest prints them: one numbered line per captured
;; scene with its name and duration, in the order they play.
(define (film-table)
  (let loop ((rest %scenes) (index 1) (out '()))
    (if (null? rest)
      (apply string-append (reverse out))
      (loop (cdr rest)
            (+ index 1)
            (cons (format #f "  scene ~2,'0d  ~a (~,1fs)~%"
                          index
                          (cadr (car rest))
                          (caddr (car rest)))
                  out)))))

(define (write-manifest out)
  (let* ((hash (sha256-file out))
         (size (stat:size (stat out)))
         (total (reduce + 0 (map caddr %scenes)))
         (dirty (git-value (list "status" "--porcelain")))
         (manifest
          (string-append
           "anansi demo gif\n"
           "================\n"
           "output: " (display-path out) "\n"
           "sha256: " (or hash "unavailable") "\n"
           "bytes: " (number->string size) "\n"
           "scenes: " (number->string (length %scenes)) "\n"
           "duration-seconds: " (format #f "~,1f" total) "\n"
           "film:\n"
           (film-table)
           (format #f "  (frames are kept under ~a)~%" (display-path %work))
           "engine: " %engine "\n"
           "frame-rate: " (number->string %frame-rate) "\n"
           "gif-width: " (number->string %gif-width) "\n"
           "window: " (format #f "~ax~a+~a,~a"
                              (list-ref %window-rect 2)
                              (list-ref %window-rect 3)
                              (car %window-rect)
                              (cadr %window-rect)) "\n"
           "display: " %display "\n"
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
    "  --out FILE             write the GIF to FILE\n"
    "                         (default " %default-out ")\n"
    "  --work DIR             keep scenes and logs under DIR\n"
    "                         (default " %default-work ")\n"
    "  --config FILE          the Scheme config the film shows\n"
    "                         (default " %default-config ")\n"
    "  --display DISPLAY      film on DISPLAY instead of starting Xvfb\n"
    "  --allow-shared-display reuse $DISPLAY when no Xvfb is installed\n"
    "  --help                 show this text\n"
    "\n"
    "ANANSI_ENGINE picks the engine: chromium (the default) needs the pinned\n"
    "CEF distribution, webkit needs WebKitGTK 6.0 and no CEF.\n"
    "\n"
    "The script needs maak, cargo, ffmpeg, xdotool and a Guile with guile-json.\n"
    "Xvfb is preferred and is required for an isolated, repeatable run.\n")))

(define (parse-arguments arguments)
  (let loop ((rest arguments)
             (out %default-out)
             (work %default-work)
             (config %default-config)
             (display #f)
             (shared? #f))
    (cond
      [(null? rest) (list out work config display shared?)]
      [(string=? (car rest) "--help") (usage) (exit 0)]
      [(string=? (car rest) "--out")
       (unless (pair? (cdr rest)) (die "--out needs a file"))
       (loop (cddr rest) (cadr rest) work config display shared?)]
      [(string=? (car rest) "--work")
       (unless (pair? (cdr rest)) (die "--work needs a directory"))
       (loop (cddr rest) out (cadr rest) config display shared?)]
      [(string=? (car rest) "--config")
       (unless (pair? (cdr rest)) (die "--config needs a file"))
       (loop (cddr rest) out work (cadr rest) display shared?)]
      [(string=? (car rest) "--display")
       (unless (pair? (cdr rest)) (die "--display needs a display name"))
       (loop (cddr rest) out work config (cadr rest) shared?)]
      [(string=? (car rest) "--allow-shared-display")
       (loop (cdr rest) out work config display #t)]
      [else (die "unknown argument ~s; --help lists the options" (car rest))])))

;; ====== Main ======

(define (main arguments)
  (let* ((options (parse-arguments arguments))
         (out (absolute-path (list-ref options 0)))
         (work (absolute-path (list-ref options 1)))
         (config-source (absolute-path (list-ref options 2)))
         (requested-display (list-ref options 3))
         (shared? (list-ref options 4)))
    (unless (file-exists? config-source)
      (die "the config file ~a does not exist" config-source))
    (require-program "maak")
    (require-program "cargo")
    (require-program "ffmpeg")
    (require-program "xdotool")
    (let* ((guile (core-interpreter))
           (engine (demo-engine))
           (root (and (string=? engine "chromium") (cef-root)))
           (config (path work "config.scm"))
           (config-page (path work "config.html"))
           (settings-page (path work "settings.html"))
           (keys-page (path work "keys.html")))
      (set! %core-guile guile)
      (set! %engine engine)
      (set! %work work)
      (delete-tree work)
      (make-directories work)
      (make-directories (dirname out))
      ;; `maak window' names these two directories itself, so a demo run clears
      ;; them rather than inherit a profile or a socket from an earlier session.
      (delete-tree (path %root "reports/window/cache"))
      (delete-tree (path %root "reports/window/runtime"))
      (write-file config (slurp config-source))
      (prebuild engine root)
      (render-config-page config config-page)
      (render-settings-page config settings-page guile)
      (render-keys-page keys-page)
      (log-info "config: ~a" config)
      (let ((display (start-display requested-display shared?)))
        (set! %display display)
        (set! %window-rect #f)
        (set! %scenes '())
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
              (film (list window config-page config settings-page keys-page))
              (quit-app!)
              (assemble-gif out)
              (write-manifest out)
              (log-info "wrote ~a (~a scenes, ~a)"
                        out
                        (length %scenes)
                        (if (which "sha256sum")
                          (string-append "sha256 "
                                         (sha256-file out))
                          "no sha256sum"))))
          (lambda ()
            (stop-app!)
            (stop-display!))))
      0)))

(exit (main (cdr (command-line))))
