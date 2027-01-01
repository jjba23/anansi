;;; anansi.el --- commands for the anansi editor client -*- lexical-binding: t; -*-

;; Copyright © Josep Bigorra <jjbigorra@gmail.com>
;; Author: Josep Bigorra <jjbigorra@gmail.com>
;; URL: https://github.com/jjba23/anansi
;; Version: 1.1.45
;; Package-Requires: ((emacs "27.1") (anansi-client "1.1.45"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: MIT

;; The user-facing half of the Emacs client (M13-03, M13-04): a session buffer
;; that mirrors the browser's state, completion over the live command registry
;; and over `client.search', tab and buffer switching by id, an Org outline of
;; the tab tree and an Org link to the focused page.  The page stays in anansi's
;; window and keeps its keys (ADR-049); nothing here renders the page.

;;; Code:

(require 'anansi-client)
(require 'seq)
(require 'subr-x)

(defvar completion-extra-properties)

(declare-function org-mode "org")
(declare-function org-store-link-props "ol" (&rest plist))
(declare-function org-link-make-string "ol" (link &optional description))

(defcustom anansi-session-buffer-name "*anansi-session*"
  "Name of the buffer that mirrors the running session's state."
  :group 'anansi
  :type 'string)

(defcustom anansi-tabs-buffer-name "*anansi-tabs*"
  "Name of the buffer that shows the tab tree as an Org outline."
  :group 'anansi
  :type 'string)

(defcustom anansi-command-buffer-name "*anansi-command*"
  "Name of the buffer that describes one anansi command."
  :group 'anansi
  :type 'string)

(defcustom anansi-session-header-line t
  "When non-nil, mirror the session's mode line in the session header line."
  :group 'anansi
  :type 'boolean)

(defface anansi-session-active-face
  '((t :inherit bold))
  "Face for the active tab or focused buffer in the session buffer."
  :group 'anansi)

(defface anansi-session-dim-face
  '((t :inherit shadow))
  "Face for secondary facts in the session buffer."
  :group 'anansi)

(defface anansi-session-echo-face
  '((t :inherit font-lock-warning-face))
  "Face for the browser's echo rows in the session buffer."
  :group 'anansi)

(defface anansi-session-selected-face
  '((t :inherit highlight))
  "Face for the selected row of an open prompt."
  :group 'anansi)

(defface anansi-session-header-face
  '((t :inherit header-line))
  "Face for the session buffer's header line."
  :group 'anansi)

(defvar anansi-session-tab-keymap
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'anansi-session-activate-tab-at-point)
    (define-key map [mouse-1] #'anansi-session-activate-tab-at-point)
    map)
  "Keymap on a tab row in the session buffer.")

(defvar anansi-session-buffer-keymap
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'anansi-session-activate-buffer-at-point)
    (define-key map [mouse-1] #'anansi-session-activate-buffer-at-point)
    map)
  "Keymap on a buffer row in the session buffer.")

(defvar anansi-session-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'anansi-session-refresh)
    (define-key map (kbd "q") #'quit-window)
    (define-key map (kbd "n") #'anansi-next-tab)
    (define-key map (kbd "p") #'anansi-previous-tab)
    (define-key map (kbd "t") #'anansi-switch-tab)
    (define-key map (kbd "b") #'anansi-switch-buffer)
    (define-key map (kbd "o") #'anansi-open)
    (define-key map (kbd "l") #'anansi-insert-org-link)
    (define-key map (kbd "s") #'anansi-search)
    (define-key map (kbd "m") #'anansi-run-command)
    (define-key map (kbd "d") #'anansi-describe-command)
    (define-key map (kbd "RET") #'anansi-session-activate-at-point)
    map)
  "Keymap for `anansi-session-mode'.")

(define-derived-mode anansi-session-mode special-mode "Anansi"
  "Major mode for the buffer that mirrors the anansi session state.
\\{anansi-session-mode-map}")

(defmacro anansi--report (&rest body)
  "Run BODY, turning `anansi-client-error' into a message interactively."
  (declare (indent 0) (debug t))
  `(condition-case err
       (progn ,@body)
     (anansi-client-error
      (if (called-interactively-p 'interactive)
          (user-error "anansi: %s" (anansi-client-error-sentence err))
        (signal (car err) (cdr err))))))

;;; Faces and rendering

(defun anansi--mode-line-span-text (span)
  "Return one mode-line SPAN propertized for the session header line."
  (let* ((role (or (anansi-client-get 'role span) ""))
         (text (or (anansi-client-get 'text span) ""))
         (face (cond
                 ((member role '("mode" "buffer")) 'bold)
                 ((member role '("zoom" "find")) 'anansi-session-dim-face)
                 (t 'anansi-session-header-face))))
    (propertize text 'face face)))

(defun anansi-session-header-line-string (state)
  "Return STATE rendered as one header line, or nil with no state."
  (when state
    (let ((parts
           (delq nil
                 (list
                  (mapconcat #'anansi--mode-line-span-text
                             (anansi-client-state-mode-line-spans state)
                             "  ")
                  (let ((echo (anansi-client-state-echo state)))
                    (and echo (car (last echo))))
                  (let ((prompt (anansi-client-state-prompt state)))
                    (and prompt
                         (anansi-client-true-p (anansi-client-get 'open prompt))
                         (format "Prompt: %s: %s"
                                 (or (anansi-client-get 'title prompt) "")
                                 (or (anansi-client-get 'input prompt) ""))))))))
      (when parts
        (propertize (mapconcat #'identity parts "  |  ")
                    'face 'anansi-session-header-face)))))

(defun anansi-session--insert-tab (tab)
  "Insert TAB's row into the current session buffer."
  (let* ((id (anansi-client-get 'id tab))
         (active (anansi-client-true-p (anansi-client-get 'active tab)))
         (text (anansi-client-format-tab tab))
         (face (if active 'anansi-session-active-face 'default)))
    (insert (propertize text
                        'face face
                        'anansi-tab-id id
                        'keymap anansi-session-tab-keymap
                        'mouse-face 'highlight
                        'help-echo (format "Mouse-1 or RET: activate tab #%s" id))
            "\n")))

(defun anansi-session--insert-buffer (buffer)
  "Insert BUFFER's row into the current session buffer."
  (let* ((id (anansi-client-get 'id buffer))
         (focused (anansi-client-true-p (anansi-client-get 'focused buffer)))
         (text (anansi-client-format-buffer buffer))
         (face (if focused 'anansi-session-active-face 'default)))
    (insert (propertize text
                        'face face
                        'anansi-buffer-id id
                        'keymap anansi-session-buffer-keymap
                        'mouse-face 'highlight
                        'help-echo (format "Mouse-1 or RET: focus buffer %s" id))
            "\n")))

(defun anansi-session--insert-prompt (prompt)
  "Insert the open PROMPT rows into the current session buffer."
  (let ((selected (anansi-client-get 'selected prompt))
        (rows (anansi-client-get 'rows prompt))
        (index 0))
    (dolist (row rows)
      (let ((text (format "  %s  %s  %s"
                          (or (anansi-client-get 'title row) "")
                          (or (anansi-client-get 'detail row) "")
                          (or (anansi-client-get 'annotation row) ""))))
        (insert (propertize
                 text
                 'face (if (equal index selected)
                           'anansi-session-selected-face
                         'default))
                "\n"))
      (setq index (1+ index)))))

(defun anansi-session--insert-state (state)
  "Insert STATE into the current buffer, propertized and actionable."
  (if (null state)
      (insert (propertize "No session state yet.\n"
                          'face 'anansi-session-dim-face))
    (let ((echo (anansi-client-state-echo state))
          (prompt (anansi-client-state-prompt state))
          (tabs (anansi-client-state-tabs state))
          (buffers (anansi-client-state-buffers state)))
      (when (> (length echo) 0)
        (insert (propertize "Echo\n" 'face 'bold))
        (dolist (line echo)
          (insert (propertize (format "  %s\n" line)
                              'face 'anansi-session-echo-face)))
        (insert "\n"))
      (insert (propertize "Tabs\n" 'face 'bold))
      (if tabs
          (dolist (tab tabs)
            (anansi-session--insert-tab tab))
        (insert (propertize "  none\n" 'face 'anansi-session-dim-face)))
      (insert "\n"
              (propertize "Buffers\n" 'face 'bold))
      (if buffers
          (dolist (buffer buffers)
            (anansi-session--insert-buffer buffer))
        (insert (propertize "  none\n" 'face 'anansi-session-dim-face)))
      (when (and prompt (anansi-client-true-p (anansi-client-get 'open prompt)))
        (insert "\n"
                (propertize (format "Prompt: %s\n"
                                    (or (anansi-client-get 'title prompt) ""))
                            'face 'bold)
                (propertize (format "  input: %s (%s/%s)\n"
                                    (or (anansi-client-get 'input prompt) "")
                                    (if (numberp (anansi-client-get 'selected prompt))
                                        (1+ (anansi-client-get 'selected prompt))
                                      0)
                                    (or (anansi-client-get 'total prompt) 0))
                            'face 'anansi-session-dim-face))
        (anansi-session--insert-prompt prompt))
      (insert "\n"
              (propertize
               "RET activate  n/p switch tab  t choose tab  b choose buffer  m command  d describe  s search  g refresh  q quit\n"
               'face 'anansi-session-dim-face)))))

(defun anansi-render-session-buffer ()
  "Rewrite the session buffer from the last known state, when it is live."
  (let ((buffer (get-buffer anansi-session-buffer-name)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((inhibit-read-only t)
              (point (point))
              (was-empty (= (point-min) (point-max)))
              (state (anansi-client-cached-state)))
          (erase-buffer)
          (setq header-line-format
                (and anansi-session-header-line
                     (anansi-session-header-line-string state)))
          (anansi-session--insert-state state)
          (goto-char (if was-empty (point-min) (min point (point-max)))))))))

(defun anansi-session-render-buffer ()
  "Rewrite the session buffer from the cached state; keep its point."
  (anansi-render-session-buffer))

(add-hook 'anansi-client-state-changed-functions #'anansi-render-session-buffer)

(defun anansi--lost-connection (sentence)
  "Note SENTENCE in the session buffer and the echo area."
  (anansi-render-session-buffer)
  (message "anansi: %s" sentence))

(add-hook 'anansi-client-disconnected-functions #'anansi--lost-connection)

;;; The session buffer

;;;###autoload
(defun anansi-session ()
  "Show the buffer that mirrors the running anansi session.
Connects to the core if necessary and fetches the current state."
  (interactive)
  (anansi--report
    (anansi-client-ensure-connection)
    (anansi-client-state t)
    (let ((buffer (get-buffer-create anansi-session-buffer-name)))
      (with-current-buffer buffer
        (anansi-session-mode)
        (anansi-render-session-buffer))
      (pop-to-buffer buffer))))

(defun anansi-session-refresh ()
  "Fetch the session state again and redraw the session buffer."
  (interactive)
  (anansi--report
    (anansi-client-state t)
    (anansi-render-session-buffer)
    (message "anansi: session refreshed")))

(defun anansi-disconnect ()
  "Close the connection to the running anansi core, if any."
  (interactive)
  (anansi-client-disconnect)
  (message "anansi: disconnected"))

(defun anansi-reconnect ()
  "Drop the connection and connect to the anansi core again."
  (interactive)
  (anansi--report
    (anansi-client-reconnect)
    (when (get-buffer anansi-session-buffer-name)
      (anansi-client-state t)
      (anansi-render-session-buffer))
    (message "anansi: reconnected")))

(defun anansi-session-activate-tab-at-point ()
  "Activate the tab whose row point is on, or report that there is none."
  (interactive)
  (let ((id (or (get-text-property (point) 'anansi-tab-id)
                (and (> (point) (point-min))
                     (get-text-property (1- (point)) 'anansi-tab-id)))))
    (if id
        (anansi-switch-tab id)
      (user-error "anansi: no tab on this line"))))

(defun anansi-session-activate-buffer-at-point ()
  "Focus the buffer whose row point is on, or report that there is none."
  (interactive)
  (let ((id (or (get-text-property (point) 'anansi-buffer-id)
                (and (> (point) (point-min))
                     (get-text-property (1- (point)) 'anansi-buffer-id)))))
    (if id
        (anansi-switch-buffer id)
      (user-error "anansi: no buffer on this line"))))

(defun anansi-session-activate-at-point ()
  "Activate the tab or buffer whose row point is on."
  (interactive)
  (cond
    ((or (get-text-property (point) 'anansi-tab-id)
         (and (> (point) (point-min))
              (get-text-property (1- (point)) 'anansi-tab-id)))
     (anansi-session-activate-tab-at-point))
    ((or (get-text-property (point) 'anansi-buffer-id)
         (and (> (point) (point-min))
              (get-text-property (1- (point)) 'anansi-buffer-id)))
     (anansi-session-activate-buffer-at-point))
    (t (user-error "anansi: no tab or buffer on this line"))))

;;; Commands

;;;###autoload
(defun anansi-open (url)
  "Open URL in the running anansi session.
This runs the core's `open-url' command, the same command a keypress reaches."
  (interactive "sURL: ")
  (anansi--report
    (anansi-client-command "open-url" (list url))
    (message "anansi: opened %s" url)))

;;;###autoload
(defun anansi-browse-url (url &optional new-window)
  "Open URL in the running anansi session, as a `browse-url' backend.
With NEW-WINDOW non-nil the URL opens in a new tab instead of the focused one.
Use this as `browse-url-browser-function' to send Emacs's own link and
web-search commands to anansi."
  (interactive "sURL: \nP")
  (anansi--report
    (if new-window
        (anansi-client-command "tab-new" (list url))
      (anansi-client-command "open-url" (list url)))
    (message "anansi: opened %s" url)))

;;;###autoload
(defun anansi-browse-url-new-window (url &rest _ignored)
  "Open URL in a new anansi tab, for `browse-url' handlers.
IGNORED are any extra arguments a browse-url handler passes."
  (anansi-browse-url url t))

(defun anansi-read-argument (name kind)
  "Read one argument called NAME of interactive KIND."
  (cond
    ((equal kind "number")
     (read-number (format "%s: " (or name "Number"))))
    ((equal kind "url")
     (read-string (format "%s: " (or name "URL"))))
    ((equal kind "engine")
     (completing-read (format "%s: " (or name "Engine"))
                      '("chromium" "webkit" "servo" "mock")
                      nil nil))
    ((equal kind "id")
     (read-string (format "%s: " (or name "Id"))))
    (t
     (read-string (format "%s: " (or name "value"))))))

(defun anansi--command-annotation (registry candidate)
  "Return the completion annotation for command CANDIDATE in REGISTRY."
  (let* ((command (anansi-client-registry-command registry candidate))
         (summary (or (anansi-client-get 'summary command) ""))
         (keys (anansi-client-registry-keys registry candidate)))
    (concat "  "
            (if keys (format "%s  " (string-join keys ", ")) "")
            summary)))

;;;###autoload
(defun anansi-run-command (name &optional arguments)
  "Run command NAME in the running anansi session.
Interactively, complete the name over the live registry, annotated with its
keys and summary, and prompt for each argument the command asks for; with
ARGUMENTS, pass them directly without prompting."
  (interactive
   (let* ((registry (anansi-client-registry t))
          (commands (anansi-client-registry-commands registry))
          (names (mapcar (lambda (command) (anansi-client-get 'name command))
                         commands))
          (completion-extra-properties
           (list :annotation-function
                 (lambda (candidate)
                   (anansi--command-annotation registry candidate))))
          (name (completing-read "anansi command: " names nil t))
          (command (anansi-client-registry-command registry name))
          (kinds (append (anansi-client-get 'interactive command) nil))
          (arg-names (append (anansi-client-get 'arguments command) nil))
          (args nil))
     (while kinds
       (push (anansi-read-argument (car arg-names) (car kinds)) args)
       (setq kinds (cdr kinds)
             arg-names (cdr arg-names)))
     (list name (nreverse args))))
  (anansi--report
    (if arguments
        (anansi-client-command name (append arguments nil))
      (anansi-client-command name))
    (message "anansi: ran %s" name)))

;;;###autoload
(defun anansi-describe-command (name)
  "Describe the anansi command NAME from the live registry."
  (interactive
   (let* ((registry (anansi-client-registry t))
          (names (anansi-client-registry-command-names registry)))
     (list (completing-read "Describe anansi command: " names nil t))))
  (anansi--report
    (let* ((registry (anansi-client-registry t))
           (command (anansi-client-registry-command registry name))
           (buffer (get-buffer-create anansi-command-buffer-name)))
      (unless command
        (signal 'anansi-client-command-error
                (list "unknown-command"
                      (format "there is no command named %s" name))))
      (with-current-buffer buffer
        (unless (derived-mode-p 'special-mode)
          (special-mode))
        (let ((inhibit-read-only t)
              (keys (anansi-client-registry-keys registry name))
              (arguments (append (anansi-client-get 'arguments command) nil))
              (kinds (append (anansi-client-get 'interactive command) nil))
              (documentation (or (anansi-client-get 'documentation command) "")))
          (erase-buffer)
          (insert (propertize (format "%s%s\n"
                                      name
                                      (if arguments
                                          (format " (%s)" (string-join arguments " "))
                                        ""))
                              'face 'bold))
          (when keys
            (insert (propertize (format "Keys: %s\n" (string-join keys ", "))
                                'face 'anansi-session-dim-face)))
          (insert (or (anansi-client-get 'summary command) "")
                  "\n\n"
                  documentation
                  "\n")
          (when kinds
            (insert "\n"
                    (propertize
                     (format "Interactively it asks for: %s\n"
                             (string-join kinds ", "))
                     'face 'anansi-session-dim-face)))
          (goto-char (point-min))))
      (pop-to-buffer buffer))))

(defun anansi-next-tab ()
  "Switch the running anansi session to its next tab."
  (interactive)
  (anansi--report
    (anansi-client-command "tab-next")
    (message "anansi: next tab")))

(defun anansi-previous-tab ()
  "Switch the running anansi session to its previous tab."
  (interactive)
  (anansi--report
    (anansi-client-command "tab-previous")
    (message "anansi: previous tab")))

(defun anansi-tab-choice-entries (state)
  "Return completion entries (DISPLAY . ID) for STATE's tabs."
  (mapcar
   (lambda (tab)
     (let* ((depth (or (anansi-client-get 'depth tab) 0))
            (active (anansi-client-true-p (anansi-client-get 'active tab)))
            (pinned (anansi-client-true-p (anansi-client-get 'pinned tab)))
            (id (anansi-client-get 'id tab))
            (title (or (anansi-client-get 'title tab) ""))
            (url (or (anansi-client-get 'url tab) "")))
       (cons (format "%s%s%s#%s %s  %s"
                     (make-string (* 2 depth) ?\s)
                     (if active "> " "  ")
                     (if pinned "* " "  ")
                     id title url)
             id)))
   (anansi-client-state-tabs state)))

;;;###autoload
(defun anansi-switch-tab (&optional id)
  "Switch the running anansi session to tab ID, completing when ID is nil.
Interactively the tabs are offered in tree order with their titles and URLs."
  (interactive
   (list
    (let* ((state (anansi-client-state t))
           (entries (anansi-tab-choice-entries state)))
      (if (null entries)
          (user-error "anansi: the session has no tabs")
        (cdr (assoc (completing-read "Switch to tab: "
                                     (mapcar #'car entries) nil t)
                    entries))))))
  (anansi--report
    (let ((wanted (or id
                      (let ((active (anansi-client-state-active-tab-object
                                     (anansi-client-state t))))
                        (and active (anansi-client-get 'id active))))))
      (unless wanted
        (signal 'anansi-client-error '("the session has no active tab to name")))
      (anansi-client-command "tab-activate" (list wanted))
      (message "anansi: activated tab #%s" wanted))))

(defun anansi-buffer-choice-entries (state)
  "Return completion entries (DISPLAY . ID) for STATE's buffers."
  (mapcar
   (lambda (buffer)
     (let* ((id (anansi-client-get 'id buffer))
            (focused (anansi-client-true-p (anansi-client-get 'focused buffer)))
            (title (or (anansi-client-get 'title buffer) ""))
            (url (or (anansi-client-get 'url buffer) ""))
            (load-state (or (anansi-client-get 'load-state buffer) "")))
       (cons (format "%s%s %s  %s [%s]"
                     (if focused "> " "  ")
                     id title url load-state)
             id)))
   (anansi-client-state-buffers state)))

;;;###autoload
(defun anansi-switch-buffer (&optional id)
  "Focus buffer ID in the running anansi session, completing when ID is nil.
Interactively the buffers are offered with their ids, titles and URLs."
  (interactive
   (list
    (let* ((state (anansi-client-state t))
           (entries (anansi-buffer-choice-entries state)))
      (if (null entries)
          (user-error "anansi: the session has no buffers")
        (cdr (assoc (completing-read "Switch to buffer: "
                                     (mapcar #'car entries) nil t)
                    entries))))))
  (anansi--report
    (let ((wanted (or id
                      (let ((focused (anansi-client-state-focused-buffer
                                      (anansi-client-state t))))
                        (and focused (or focused ""))))))
      (unless (and wanted (> (length (format "%s" wanted)) 0))
        (signal 'anansi-client-error '("the session has no focused buffer to name")))
      (anansi-client-command "buffer-activate" (list wanted))
      (message "anansi: focused buffer %s" wanted))))

;;; The tab tree as an Org outline

(defun anansi-tabs-outline-string (state)
  "Return STATE's tab tree as an Org outline string."
  (mapconcat
   (lambda (tab)
     (let* ((depth (or (anansi-client-get 'depth tab) 0))
            (title (or (anansi-client-get 'title tab) ""))
            (url (or (anansi-client-get 'url tab) ""))
            (active (anansi-client-true-p (anansi-client-get 'active tab)))
            (tags (if active " :active:" "")))
       (format "%s %s%s\n  %s\n"
               (make-string (1+ depth) ?*)
               title tags
               url)))
   (anansi-client-state-tabs state)
   ""))

(defun anansi-tabs-outline ()
  "Show the running session's tab tree as an Org outline."
  (interactive)
  (anansi--report
    (anansi-client-ensure-connection)
    (let ((state (anansi-client-state t))
          (buffer (get-buffer-create anansi-tabs-buffer-name)))
      (with-current-buffer buffer
        (unless (derived-mode-p 'org-mode)
          (org-mode))
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (anansi-tabs-outline-string state))
          (goto-char (point-min))))
      (pop-to-buffer buffer))))

;;; Org links

(defun anansi-current-page (state)
  "Return (URL . TITLE) for STATE's focused buffer, or nil."
  (let ((buffer (anansi-client-state-focused-buffer-object state)))
    (when buffer
      (cons (anansi-client-get 'url buffer)
            (anansi-client-get 'title buffer)))))

(defun anansi-org-link-string (url title)
  "Return an Org link to URL with TITLE as its description."
  (let ((description (or title url)))
    (if (fboundp 'org-link-make-string)
        (org-link-make-string url description)
      (format "[[%s][%s]]"
              url
              (replace-regexp-in-string "\\]" "\\\\]" description)))))

(defun anansi-insert-org-link ()
  "Insert an Org link to the focused page of the running anansi session."
  (interactive)
  (anansi--report
    (anansi-client-ensure-connection)
    (let* ((page (anansi-current-page (anansi-client-state)))
           (url (or (and page (car page)) (read-string "URL: ")))
           (title (or (and page (cdr page))
                      (read-string "Title: " (or url "")))))
      (insert (anansi-org-link-string url title))
      (message "anansi: inserted a link to %s" url))))

(defun anansi-org-store-link ()
  "Store an Org link to the focused anansi page for `org-store-link'."
  (when (anansi-client-connected-p)
    (let* ((page (anansi-current-page (anansi-client-state)))
           (url (and page (car page)))
           (title (and page (cdr page))))
      (when (and url (> (length url) 0))
        (org-store-link-props :type "https"
                              :link url
                              :description (or title url))
        url))))

(with-eval-after-load 'org
  (add-hook 'org-store-link-functions #'anansi-org-store-link))

;;; Search

(defun anansi-search-candidates (rows)
  "Return completion candidates for ROWS from `client.search'.
Each candidate is (DISPLAY . ROW), with the source and URL beside the title."
  (mapcar (lambda (row)
            (cons (format "%s  [%s] %s"
                          (or (anansi-client-get 'title row) "")
                          (or (anansi-client-get 'source row) "")
                          (or (anansi-client-get 'url row) ""))
                  row))
          rows))

(defun anansi-search-open-row (row)
  "Open the chosen ROW from `client.search' in the running session."
  (let ((source (anansi-client-get 'source row))
        (id (anansi-client-get 'id row))
        (url (anansi-client-get 'url row)))
    (cond
      ((and (equal source "buffer") id)
       (let ((buffer-id (if (and (stringp id) (string-prefix-p "buffer-" id))
                            (substring id (length "buffer-"))
                          id)))
         (anansi-client-command "buffer-activate" (list buffer-id))
         (message "anansi: focused buffer %s" buffer-id)))
      ((and url (> (length url) 0))
       (anansi-client-command "open-url" (list url))
       (message "anansi: opened %s" url))
      (t (message "anansi: the chosen row names nowhere to open")))))

(defun anansi-search (query &optional sources)
  "Search the running session for QUERY and open the chosen row.
SOURCES is an optional list of \"history\", \"bookmark\" or \"buffer\"."
  (interactive "sSearch anansi: ")
  (anansi--report
    (let* ((result (anansi-client-search query sources))
           (rows (anansi-client-get 'rows result))
           (candidates (anansi-search-candidates rows)))
      (if (null candidates)
          (message "anansi: no matches for %s" query)
        (let* ((completion-extra-properties
                (list :annotation-function
                      (lambda (candidate)
                        (let ((row (cdr (assoc candidate candidates))))
                          (format "  %s"
                                  (or (anansi-client-get 'detail row) ""))))))
               (choice (completing-read (format "anansi search (%s): " query)
                                        (mapcar #'car candidates) nil t))
               (row (cdr (assoc choice candidates))))
          (anansi-search-open-row row))))))

(defun anansi-search-history (query)
  "Search the running session's visit tree for QUERY and open the chosen row."
  (interactive "sSearch history: ")
  (anansi-search query '("history")))

(defun anansi-search-bookmarks (query)
  "Search the running session's bookmarks for QUERY and open the chosen row."
  (interactive "sSearch bookmarks: ")
  (anansi-search query '("bookmark")))

(provide 'anansi)
;;; anansi.el ends here
