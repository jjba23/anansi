;;; anansi.el --- commands for the anansi editor client -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The user-facing half of the Emacs client (M13-03, M13-04): a session buffer
;; that mirrors the browser's state, `completing-read' over the live command
;; registry and over `client.search', tab cycling, an Org outline of the tab
;; tree, and an Org link to the focused page.  The page stays in anansi's window
;; and keeps its keys (ADR-049); nothing here renders the page.

;;; Code:

(require 'anansi-client)
(require 'seq)
(require 'subr-x)

(declare-function org-mode "org")
(declare-function org-store-link-props "ol" (&rest plist))

(defcustom anansi-session-buffer-name "*anansi-session*"
  "Name of the buffer that mirrors the running session's state."
  :group 'anansi
  :type 'string)

(defcustom anansi-tabs-buffer-name "*anansi-tabs*"
  "Name of the buffer that shows the tab tree as an Org outline."
  :group 'anansi
  :type 'string)

(defvar anansi-session-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'anansi-session-refresh)
    (define-key map (kbd "q") #'quit-window)
    (define-key map (kbd "n") #'anansi-next-tab)
    (define-key map (kbd "p") #'anansi-previous-tab)
    (define-key map (kbd "o") #'anansi-open)
    (define-key map (kbd "l") #'anansi-insert-org-link)
    map)
  "Keymap for `anansi-session-mode'.")

(define-derived-mode anansi-session-mode special-mode "Anansi"
  "Major mode for the buffer that mirrors the anansi session state.")

(defun anansi-render-session-buffer ()
  "Rewrite the session buffer from the last known state, when it is live."
  (let ((buffer (get-buffer anansi-session-buffer-name)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (anansi-client-format-state (anansi-client-cached-state)))
          (goto-char (point-min)))))))

(add-hook 'anansi-client-state-changed-functions #'anansi-render-session-buffer)

;;;###autoload
(defun anansi-session ()
  "Show the buffer that mirrors the running anansi session.
Connects to the core if necessary and fetches the current state."
  (interactive)
  (anansi-client-ensure-connection)
  (anansi-client-state t)
  (let ((buffer (get-buffer-create anansi-session-buffer-name)))
    (with-current-buffer buffer
      (anansi-session-mode)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (anansi-client-format-state (anansi-client-cached-state)))
        (goto-char (point-min))))
    (pop-to-buffer buffer)))

(defun anansi-session-refresh ()
  "Fetch the session state again and redraw the session buffer."
  (interactive)
  (anansi-client-state t)
  (anansi-render-session-buffer)
  (message "anansi: session refreshed"))

;;; Commands

(defun anansi-open (url)
  "Open URL in the running anansi session.
This runs the core's `open-url' command, the same command a keypress reaches."
  (interactive "sURL: ")
  (anansi-client-command "open-url" (list url))
  (message "anansi: opened %s" url))

(defun anansi-read-argument (name kind)
  "Read one argument called NAME of interactive KIND."
  (cond
    ((equal kind "number")
     (number-to-string (read-number (format "%s: " (or name "number")))))
    ((equal kind "url")
     (read-string (format "%s: " (or name "URL"))))
    (t
     (read-string (format "%s: " (or name "value"))))))

(defun anansi-run-command (name &optional arguments)
  "Run command NAME in the running anansi session.
Interactively, complete the name over the live registry and prompt for each
argument the command asks for; with ARGUMENTS, pass them directly without
prompting (which is also what a programmatic caller does)."
  (interactive
   (let* ((registry (anansi-client-registry t))
          (commands (anansi-client-registry-commands registry))
          (names (mapcar (lambda (command) (anansi-client-get 'name command))
                         commands))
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
  (if (and arguments (seq-filter #'identity arguments))
      (anansi-client-command name (append arguments nil))
    (anansi-client-command name))
  (message "anansi: ran %s" name))

(defun anansi-next-tab ()
  "Switch the running anansi session to its next tab."
  (interactive)
  (anansi-client-command "tab-next")
  (message "anansi: next tab"))

(defun anansi-previous-tab ()
  "Switch the running anansi session to its previous tab."
  (interactive)
  (anansi-client-command "tab-previous")
  (message "anansi: previous tab"))

;;; The tab tree as an Org outline

(defun anansi-tabs-outline-string (state)
  "Return STATE's tab tree as an Org outline string."
  (mapconcat
   (lambda (tab)
     (let* ((depth (or (anansi-client-get 'depth tab) 0))
            (title (or (anansi-client-get 'title tab) ""))
            (url (or (anansi-client-get 'url tab) ""))
            (active (anansi-client-get 'active tab))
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
    (pop-to-buffer buffer)))

;;; Org links

(defun anansi-current-page (state)
  "Return (URL . TITLE) for STATE's focused buffer, or nil."
  (let ((buffer (anansi-client-state-focused-buffer-object state)))
    (when buffer
      (cons (anansi-client-get 'url buffer)
            (anansi-client-get 'title buffer)))))

(defun anansi-org-link-string (url title)
  "Return an Org link to URL with TITLE as its description."
  (format "[[%s][%s]]" url (or title url)))

(defun anansi-insert-org-link ()
  "Insert an Org link to the focused page of the running anansi session."
  (interactive)
  (anansi-client-ensure-connection)
  (let* ((page (anansi-current-page (anansi-client-state)))
         (url (or (and page (car page)) (read-string "URL: ")))
         (title (or (and page (cdr page)) (read-string "Title: " (or url "")))))
    (insert (anansi-org-link-string url title))
    (message "anansi: inserted a link to %s" url)))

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

(defun anansi-search (query &optional sources)
  "Search the running session for QUERY and open the chosen row.
SOURCES is an optional list of \"history\", \"bookmark\" or \"buffer\"."
  (interactive "sSearch anansi: ")
  (let* ((result (anansi-client-search query sources))
         (rows (anansi-client-get 'rows result))
         (candidates (anansi-search-candidates rows)))
    (if (null candidates)
        (message "anansi: no matches for %s" query)
      (let* ((choice (completing-read (format "anansi search (%s): " query)
                                      (mapcar #'car candidates) nil t))
             (row (cdr (assoc choice candidates)))
             (url (anansi-client-get 'url row)))
        (when (and url (> (length url) 0))
          (anansi-client-command "open-url" (list url))
          (message "anansi: opened %s" url))))))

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
