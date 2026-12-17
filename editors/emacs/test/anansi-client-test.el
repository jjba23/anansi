;;; anansi-client-test.el --- ERT suite for the anansi editor client -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The Emacs client's tests run against a *protocol double* rather than a core:
;; a local server process in this Emacs that speaks the client protocol (hello /
;; hello-ack, the four methods, the coalesced state event, and the refused cases),
;; so `maak emacs` exercises the client with no Guile core and no browser.  That
;; is the point ADR-049 makes: the protocol is a protocol, not one core's shape.

;;; Code:

(require 'ert)
(require 'json)
(require 'anansi-client)
(require 'anansi)

(defconst anansi-double-token
  (concat "0123456789abcdef0123456789abcdef"
          "0123456789abcdef0123456789abcdef")
  "The token the double compares in its handshake.")

(defvar anansi-double-log nil
  "Commands the double received, as (NAME . ARGUMENTS) pairs.")
(defvar anansi-double--url "https://example.org/"
  "The URL the double's focus is showing; `open-url' changes it.")

;;; The double's fixtures

(defun anansi-double--tab ()
  (list (cons 'id 1) (cons 'title "Example") (cons 'depth 0)
        (cons 'active t) (cons 'pinned :json-false)
        (cons 'lifecycle "live") (cons 'load-state "finished")
        (cons 'buffer "b1") (cons 'url anansi-double--url)))

(defun anansi-double--buffer ()
  (list (cons 'id "b1") (cons 'title "Example Domain")
        (cons 'url anansi-double--url) (cons 'load-state "finished")
        (cons 'engine "chromium") (cons 'modes (vector))
        (cons 'focused t)))

(defun anansi-double--window ()
  (list (cons 'index 0) (cons 'focus t) (cons 'buffer "b1")
        (cons 'title "Example Domain") (cons 'url anansi-double--url)
        (cons 'rect (vector 0 0 1280 800)) (cons 'scroll 0)
        (cons 'view "v1")))

(defun anansi-double--state ()
  (list
   (cons 'protocol 1)
   (cons 'workspace
         (list (cons 'active 1)
               (cons 'revision 1)
               (cons 'tabs (vector (anansi-double--tab)))))
   (cons 'buffers (vector (anansi-double--buffer)))
   (cons 'frame
         (list (cons 'focus "b1")
               (cons 'size (vector 1280 800))
               (cons 'windows (vector (anansi-double--window)))))
   (cons 'mode-line
         (vector (list (cons 'role "mode") (cons 'text "b1"))
                 (list (cons 'role "title") (cons 'text "Example Domain"))))
   (cons 'echo (vector "hello"))
   (cons 'prompt (list (cons 'open :json-false)))))

(defun anansi-double--registry ()
  (list
   (cons 'commands
         (vector
          (list (cons 'name "open-url")
                (cons 'summary "Open a URL.")
                (cons 'documentation "Open a URL in the focused window.")
                (cons 'arguments (vector "url"))
                (cons 'interactive (vector "url")))
          (list (cons 'name "tab-next")
                (cons 'summary "Switch to the next tab.")
                (cons 'documentation "Switch to the next tab.")
                (cons 'arguments (vector))
                (cons 'interactive (vector)))
          (list (cons 'name "quit")
                (cons 'summary "Quit the session.")
                (cons 'documentation "Quit the session.")
                (cons 'arguments (vector))
                (cons 'interactive (vector)))))
   (cons 'keymap
         (list (cons 'mode "normal")
               (cons 'bindings
                     (vector (list (cons 'key "C-x b")
                                   (cons 'command "open-url"))))
               (cons 'prefixes (vector "C-x"))))))

(defun anansi-double--rows ()
  (vector
   (list (cons 'id "bookmark-0")
         (cons 'source "bookmark")
         (cons 'title "Example Domain")
         (cons 'detail "root")
         (cons 'annotation "example.org")
         (cons 'url "https://example.org/"))))

;;; The double's server

(defun anansi-double--send (proc message)
  (process-send-string proc
                       (concat (json-serialize message
                                               :null-object nil
                                               :false-object :json-false)
                               "\n")))

(defun anansi-double--ok (proc id value)
  (anansi-double--send proc
                       (list (cons 'id id) (cons 'ok t) (cons 'value value))))

(defun anansi-double--refuse (proc id kind message)
  (anansi-double--send proc
                       (list (cons 'id id) (cons 'ok :json-false)
                             (cons 'error (list (cons 'kind kind)
                                                (cons 'message message))))))

(defun anansi-double--respond (proc id method params)
  (cond
    ((equal method "client.state")
     (anansi-double--ok proc id (anansi-double--state)))
    ((equal method "client.registry")
     (anansi-double--ok proc id (anansi-double--registry)))
    ((equal method "client.search")
     (let* ((query (anansi-client-get 'query params))
            (rows (if (and (stringp query)
                           (string-match-p "nomatch" query))
                      (vector)
                    (anansi-double--rows))))
       (anansi-double--ok proc id (list (cons 'rows rows)))))
    ((equal method "client.command")
     (let* ((name (anansi-client-get 'name params))
            (arguments (anansi-client-get 'arguments params)))
       (push (cons name arguments) anansi-double-log)
       (cond
         ((equal name "open-url")
          (if (null arguments)
              (anansi-double--refuse proc id "needs-arguments"
                                     "the command open-url takes one argument")
            (setq anansi-double--url (car arguments))
            (anansi-double--ok proc id (list (cons 'status "ok")))
            ;; A command's change arrives as a coalesced state event.
            (anansi-double--send proc
                                 (list (cons 'event "client.state")
                                       (cons 'state (anansi-double--state))))))
         ((equal name "tab-next")
          (anansi-double--ok proc id (list (cons 'status "ok"))))
         ((equal name "zoom")
          (anansi-double--refuse proc id "command-error"
                                 "the zoom factor is not a number"))
         (t
          (anansi-double--refuse proc id "unknown-command"
                                 (format "there is no command named %s" name))))))
    (t
     (anansi-double--refuse proc id "unknown-method"
                            (format "there is no method named %s" method)))))

(defun anansi-double--handle (proc message)
  (cond
    ((assq 'hello message)
     (let* ((hello (anansi-client-get 'hello message))
            (token (anansi-client-get 'token hello))
            (protocol (anansi-client-get 'protocol hello)))
       (if (and (equal token anansi-double-token)
                (equal protocol 1))
           (anansi-double--send proc
                                (list (cons 'hello-ack
                                            (list (cons 'protocol 1)
                                                  (cons 'name "anansi-core")
                                                  (cons 'version anansi-client-version)))))
         (delete-process proc))))
    ((assq 'id message)
     (anansi-double--respond proc
                             (anansi-client-get 'id message)
                             (anansi-client-get 'method message)
                             (anansi-client-get 'params message)))
    (t nil)))

(defun anansi-double--filter (proc chunk)
  (let* ((previous (or (process-get proc 'anansi-buffer) ""))
         (text (concat previous chunk))
         (lines (split-string text "\n"))
         (rest (car (last lines))))
    (process-put proc 'anansi-buffer rest)
    (dolist (line (butlast lines))
      (unless (string-blank-p line)
        (anansi-double--handle
         proc
         (json-parse-string line
                            :object-type 'alist
                            :array-type 'list
                            :null-object nil
                            :false-object nil))))))

(defun anansi-test--start-double (path)
  (make-network-process :name "anansi-double"
                        :server t
                        :family 'local
                        :service path
                        :coding 'utf-8-unix
                        :filter #'anansi-double--filter
                        :noquery t))

(defun anansi-test--pump (predicate)
  "Run process filters until PREDICATE is true or two seconds pass."
  (let ((deadline (+ (float-time) 2)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall predicate)))

(defmacro anansi-test--with-double (&rest body)
  (declare (indent 0))
  `(let* ((dir (make-temp-file "anansi-emacs-double" t))
          (path (expand-file-name "client.sock" dir))
          (anansi-client-socket path)
          (anansi-client-token-file (expand-file-name "client.token" dir))
          (anansi-client-request-timeout 2)
          (server nil))
     (unwind-protect
         (progn
           (write-region anansi-double-token nil anansi-client-token-file nil 'silent)
           (setq anansi-double-log nil
                 anansi-double--url "https://example.org/")
           (setq server (anansi-test--start-double path))
           ,@body)
       (anansi-client-disconnect)
       (when (and server (process-live-p server))
         (delete-process server))
       (delete-directory dir t))))

;;; Tests

(ert-deftest anansi-client-handshake-and-state ()
  (anansi-test--with-double
    (should (anansi-client-connect))
    (should (anansi-client-connected-p))
    (let* ((state (anansi-client-state t))
           (tabs (anansi-client-state-tabs state))
           (buffers (anansi-client-state-buffers state)))
      (should (equal (anansi-client-get 'title (car tabs)) "Example"))
      (should (equal (anansi-client-get 'url (car tabs)) "https://example.org/"))
      (should (equal (anansi-client-get 'title (car buffers)) "Example Domain"))
      (should (equal (anansi-client-state-mode-line-text state)
                     "b1  Example Domain"))
      (should (equal (anansi-client-state-echo state) '("hello")))
      (should (null (anansi-client-get 'open (anansi-client-state-prompt state)))))))

(ert-deftest anansi-client-handshake-refuses-a-wrong-token ()
  (anansi-test--with-double
    (should-error (anansi-client-connect (expand-file-name "client.sock"
                                                           (file-name-directory
                                                            anansi-client-token-file))
                                         "wrong-token")
                  :type 'anansi-client-error)))

(ert-deftest anansi-client-registry-commands-and-keys ()
  (anansi-test--with-double
    (should (anansi-client-connect))
    (let* ((registry (anansi-client-registry t))
           (commands (anansi-client-registry-commands registry))
           (open-url (anansi-client-registry-command registry "open-url")))
      (should (= (length commands) 3))
      (should (equal (anansi-client-get 'summary open-url) "Open a URL."))
      (should (equal (anansi-client-get 'arguments open-url) '("url")))
      (should (equal (anansi-client-registry-keys registry "open-url")
                     '("C-x b"))))))

(ert-deftest anansi-client-command-runs-and-pushes-state ()
  (anansi-test--with-double
    (should (anansi-client-connect))
    (anansi-client-command "open-url" '("https://example.org/changed"))
    (should (anansi-test--pump
             (lambda ()
               (equal (anansi-client-get
                       'url
                       (car (anansi-client-state-tabs
                             (anansi-client-cached-state))))
                      "https://example.org/changed"))))
    (should (equal (cdr (assoc "open-url" anansi-double-log))
                   '("https://example.org/changed")))))

(ert-deftest anansi-client-command-refusals-carry-the-kind ()
  (anansi-test--with-double
    (should (anansi-client-connect))
    (let ((needs (should-error (anansi-client-command "open-url")
                               :type 'anansi-client-command-error)))
      (should (equal (nth 1 needs) "needs-arguments")))
    (let ((unknown (should-error (anansi-client-command "no-such-command")
                                 :type 'anansi-client-command-error)))
      (should (equal (nth 1 unknown) "unknown-command")))
    (let ((refused (should-error (anansi-client-command "zoom" '("x"))
                                 :type 'anansi-client-command-error)))
      (should (equal (nth 1 refused) "command-error")))))

(ert-deftest anansi-client-search-and-candidates ()
  (anansi-test--with-double
    (should (anansi-client-connect))
    (let* ((result (anansi-client-search "Example"))
           (rows (anansi-client-get 'rows result))
           (candidates (anansi-search-candidates rows)))
      (should (= (length rows) 1))
      (should (string-match-p "Example Domain" (car (car candidates))))
      (should (string-match-p "bookmark" (car (car candidates))))
      (should (equal (anansi-client-get 'rows (anansi-client-search "nomatch"))
                     nil)))))

(ert-deftest anansi-client-format-state-and-outline ()
  (let* ((state (list
                 (cons 'protocol 1)
                 (cons 'workspace
                       (list (cons 'active 1)
                             (cons 'tabs
                                   (vector (list (cons 'id 1)
                                                 (cons 'title "Example")
                                                 (cons 'depth 0)
                                                 (cons 'active t)
                                                 (cons 'pinned :json-false)
                                                 (cons 'lifecycle "live")
                                                 (cons 'url "https://example.org/"))))))
                 (cons 'buffers (vector))
                 (cons 'frame (list (cons 'focus "")
                                    (cons 'size (vector 1280 800))
                                    (cons 'windows (vector))))
                 (cons 'mode-line
                       (vector (list (cons 'role "mode") (cons 'text "b1"))))
                 (cons 'echo (vector))
                 (cons 'prompt (list (cons 'open :json-false))))))
    (let ((text (anansi-client-format-state state))
          (outline (anansi-tabs-outline-string state)))
      (should (string-match-p "Mode line: b1" text))
      (should (string-match-p "Example" text))
      (should (string-match-p "^\\* Example :active:" outline))
      (should (string-match-p "https://example.org/" outline)))))

(ert-deftest anansi-org-link-and-current-page ()
  (should (equal (anansi-org-link-string "https://example.org/" "Example")
                 "[[https://example.org/][Example]]"))
  (let ((state (list (cons 'buffers
                           (vector (list (cons 'id "b1")
                                         (cons 'title "Example Domain")
                                         (cons 'url "https://example.org/"))))
                     (cons 'frame (list (cons 'focus "b1"))))))
    (should (equal (anansi-current-page state)
                   (cons "https://example.org/" "Example Domain")))))

(ert-deftest anansi-client-reconnect-keeps-the-session ()
  (anansi-test--with-double
    (should (anansi-client-connect))
    (should (anansi-client-state t))
    (anansi-client-reconnect)
    (should (anansi-client-connected-p))
    (should (equal (anansi-client-get 'title
                                      (car (anansi-client-state-tabs
                                            (anansi-client-state t))))
                   "Example"))))

(ert-deftest anansi-run-command-programmatic ()
  (anansi-test--with-double
    (should (anansi-client-connect))
    (anansi-run-command "tab-next")
    (should (assoc "tab-next" anansi-double-log))
    (anansi-run-command "open-url" '("https://example.org/run"))
    (should (equal (cdr (assoc "open-url" anansi-double-log))
                   '("https://example.org/run")))))

(provide 'anansi-client-test)
;;; anansi-client-test.el ends here
