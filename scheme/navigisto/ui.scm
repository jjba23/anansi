;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The terminal UI: a frame of windows, a mode line under each, and an
;;; echo area under them all.  It is drawn from the window tree and the
;;; page's runs, so a page that was split into two windows is drawn as two
;;; windows whichever engine fetched it.
;;;
;;; Keys are read one at a time in raw mode and looked up in the page's
;;; keymap, which is what makes `C-x C-f' a prefix and not a command: the
;;; `C-x' is held until the key after it arrives, and a key that is not
;;; bound says so in the echo area rather than doing nothing, because a
;;; terminal that ignored a key is a terminal a person thinks is broken.
;;;
;;; This is deliberately plain ANSI: no terminfo database to read, no
;;; curses library to link, and nothing to install before the browser can
;;; be run from a tty over ssh.

;;; Code:

(define-module (navigisto ui)
  #:use-module (ice-9 format)
  #:use-module (ice-9 match)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 rdelim)
  #:use-module (navigisto browse)
  #:use-module (navigisto buffer)
  #:use-module (navigisto command)
  #:use-module (navigisto faces)
  #:use-module (navigisto keymap)
  #:use-module (navigisto minibuffer)
  #:use-module (navigisto mode)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (ui-run
            ui-draw
            ui-draw-window
            ui-key
            ui-clear
            ui-terminal-size
            ui-binding
            ui-read-from-minibuffer))

(define *escape* "\x1b[")

(define* (ui-read-from-minibuffer prompt #:key (initial-input "")
                                  (history #f) (default #f))
  "Ask PROMPT on the terminal, and return what was typed, or #f at its end.

The terminal is put back in cooked mode while the line is typed, because
a minibuffer in raw mode would need a line editor and a line editor is
not what this browser is; the screen is cleared first so that the prompt
is read where the page was rather than under it."
  (let ((output (current-output-port)))
    (system "stty sane 2>/dev/null")
    (display (ui-clear) output)
    (display (ui-place 1 1) output)
    (display (face-apply 'minibuffer-prompt prompt) output)
    (display " " output)
    (display initial-input output)
    (force-output output)
    (let ((answer (read-line)))
      (system "stty raw -echo 2>/dev/null")
      (if (or (not answer) (eof-object? answer)) #f answer))))

(define (ui-clear)
  "Return the escape that clears the screen and puts the cursor at home."
  (string-append *escape* "H" *escape* "J"))

(define (ui-reset)
  "Return the escape that resets the face a run was drawn in."
  sgr-reset)

(define (ui-place line column)
  "Return the escape that puts the cursor at LINE and COLUMN, one-based."
  (string-append *escape* (format #f "~a;~aH" line (max 1 column))))

(define (run-text buffer run)
  "Return the text of RUN in BUFFER, with its tabs written as spaces."
  (string-replace-all
   (substring (buffer-text buffer) (run-start run) (run-end run))
   "\t" "        "))

(define (line-runs buffer line)
  "Return the runs that cover LINE of BUFFER, in reading order."
  (buffer-runs-in buffer (buffer-line-start buffer line)
                  (buffer-line-end buffer line)))

(define (ui-draw-line buffer line row width output)
  "Write LINE of BUFFER at ROW of WIDTH columns to OUTPUT, and return nothing."
  (let ((runs (line-runs buffer line)))
    (display (ui-place row 1) output)
    (display (pad-string
              (truncate-string
               (if (null? runs)
                 ""
                 (string-join (map (lambda (run) (run-text buffer run)) runs) ""))
               width)
              width)
             output)
    (force-output output)
    (display (ui-clear-face) output)))

(define (ui-clear-face)
  "Return the escape that clears the face of what is drawn next."
  sgr-reset)

(define* (ui-draw-window window x y width height output)
  "Write the lines of WINDOW inside X, Y, WIDTH and HEIGHT to OUTPUT.

The lines are drawn one at a time rather than a screen at a time,
because a page whose runs are drawn a screen at a time would be a page
that flickered when it was scrolled one line."
  (let* ((buffer (window-buffer window))
         (visible (window-visible-lines window height))
         (lines (iota visible (window-start window) 1)))
    (unless (null? lines) (let ((line (car lines)))
                            (let loop ((line line) (row y) (lines lines))
                              (when (and (not (null? lines)) (< row (+ y height)))
                                (let ((runs (line-runs buffer line)))
                                  (display (ui-place (1+ row) (1+ x)) output)
                                  (for-each
                                   (lambda (run)
                                     (display (face-apply (run-face run)
                                                          (truncate-string (run-text buffer run)
                                                                           width))
                                              output))
                                   runs)
                                  (let* ((drawn (fold + 0
                                                      (map (lambda (run)
                                                             (string-length (run-text buffer run)))
                                                           runs)))
                                         (used (min drawn width)))
                                    (display (make-string (max 0 (- width used)) #\space) output)))
                                (loop (1+ line) (1+ row) (cdr lines))))))))

(define* (ui-draw #:key (output (current-output-port))
                  (width (navigisto-width)) (height (navigisto-height)))
  "Draw the frame the browser holds, and return it."
  (let* ((frame (navigisto-frame))
         (windows (window-list frame))
         (page-height (max 1 (- height 3)))
         (rectangles (window-layout frame 0 0 width page-height))
         (buffer (window-buffer frame)))
    (display (ui-clear) output)
    (for-each (lambda (window rectangle)
                (match rectangle
                  ((x y w h) (ui-draw-window window x y w h output))))
              windows rectangles)
    (when buffer
      (display (ui-place (1+ page-height) 1) output)
      (display (face-apply 'mode-line
                           (pad-string
                            (truncate-string (mode-line-string buffer) width)
                            width))
               output))
    (display (ui-place (+ page-height 2) 1) output)
    (display (pad-string
              (truncate-string (navigisto-message) width) width)
             output)
    (display (ui-reset) output)
    (force-output output)
    frame))

(define (ui-terminal-size)
  "Return the width and the height of the terminal, as two values.

The size is read from `stty size', because a terminal that cannot say
how wide it is is a terminal this browser draws eighty columns into and
leaves the rest of the screen alone."
  (let* ((port (open-input-pipe "stty size 2>/dev/null"))
         (line (read-line port)))
    (close-pipe port)
    (if (and line (string? line) (not (eof-object? line)))
      (let ((size (string-tokenize line)))
        (if (= 2 (length size))
          (values (or (string->number (cadr size)) 80)
                  (or (string->number (car size)) 24))
          (values 80 24)))
      (values 80 24))))

(define (ui-key input)
  "Read one keystroke from INPUT, or #f at its end."
  (let ((ch (read-char input)))
    (cond ((eof-object? ch) #f)
          ((char=? ch #\x1b)
           ;; An escape sequence is read as the key it names; an escape
           ;; that names nothing is dropped rather than being read as
           ;; the escape key itself.
           (let ((next (read-char input)))
             (cond ((eof-object? next) "escape")
                   ((char=? next #\[)
                    (let loop ((chars '()))
                      (let ((next (read-char input)))
                        (if (or (eof-object? next) (char-alphabetic? next))
                          (list->string (reverse chars))
                          (loop (cons next chars))))))
                   (else "escape"))))
          ((char=? ch #\newline) "<return>")
          ((char=? ch #\tab) "TAB")
          ((char=? ch #\space) "SPC")
          ((char=? ch #\del) "DEL")
          ((char=? ch #\backspace) "DEL")
          ((and (< (char->integer ch) 32) (> (char->integer ch) 0))
           (format #f "C-~a" (integer->char (+ (char->integer ch) 96))))
          (else (string ch)))))

(define (ui-binding sequence)
  "Return what SEQUENCE is bound to, or #f.

The page's mode is asked first and the global keymap second, because a
page's mode binds `g' to reloading the page while a settings file that
bound `g' to nothing would be a settings file that hid the page's key."
  (let* ((buffer (navigisto-buffer))
         (mode (and buffer (major-mode? (buffer-major-mode buffer))))
         (binding (or (and mode (lookup-key (mode-keymap mode) sequence))
                    (lookup-key global-map sequence))))
    (and binding (if (keymap? binding) binding binding))))

(define* (ui-run #:key (input (current-input-port))
                 (output (current-output-port)))
  "Read keys from INPUT and draw the frame to OUTPUT, and return #t.

The terminal is put in raw mode while the browser runs and back to what
it was when it stops, because a browser that left a terminal raw after
it quit would leave the shell the person came back to broken."
  (call-with-values ui-terminal-size
    (lambda (width height)
      (navigisto-width! width)
      (navigisto-height! height)
      (system "stty raw -echo 2>/dev/null")
      (*minibuffer-reader* ui-read-from-minibuffer)
      (dynamic-wind
        (lambda () #t)
        (lambda ()
          (let loop ((sequence '()) (done #f))
            (if done
              done
              (begin
                (ui-draw #:output output #:width width #:height height)
                (let ((key (ui-key input)))
                  (cond ((not key) 'quit)
                        ((member key '("C-g")) 'quit)
                        (else
                          (let* ((sequence (append sequence (list key)))
                                 (binding (ui-binding sequence)))
                            (cond ((keymap? binding) (loop sequence #f))
                                  ((not binding)
                                   (navigisto-message
                                    (format #f "~a is not bound."
                                            (key-description sequence)))
                                   (loop '() #f))
                                  (else
                                    (navigisto-message "")
                                    (let ((quit
                                           (catch 'navigisto-quit
                                                  (lambda ()
                                                    (call-interactively binding)
                                                    #f)
                                                  (lambda (tag value) #t))))
                                      (if quit 'quit (loop '() #f)))))))))))))
        (lambda ()
          (system "stty sane 2>/dev/null")
          (display (ui-reset) output)
          (force-output output))))))
