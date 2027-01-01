;;; anansi-client.el --- transport for anansi's editor client socket -*- lexical-binding: t; -*-

;; Copyright © Josep Bigorra <jjbigorra@gmail.com>
;; Author: Josep Bigorra <jjbigorra@gmail.com>
;; URL: https://github.com/jjba23/anansi
;; Version: 1.1.43
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, hypermedia
;; SPDX-License-Identifier: MIT

;; The Emacs half of the core's editor-client endpoint (M13-01, M13-02).  The
;; core serves a small JSON-over-a-Unix-socket protocol; this file connects to it,
;; proves the handshake, sends requests and keeps the two coalesced projections
;; (the chrome state and the live registry) that the core pushes.
;;
;; Nothing here renders a page or holds the page's keys: the page stays in
;; anansi's window (ADR-049), and this client reads the browser's own state and
;; runs the browser's own commands by name.
;;
;; The socket and token are discovered the same way the launcher names them: the
;; socket is `ANANSI_CLIENT_SOCKET', else `client.sock' in the runtime directory
;; (`ANANSI_RUNTIME_DIR', else `$XDG_RUNTIME_DIR/anansi'); the token is the
;; `client.token' the core publishes beside its socket, else
;; `ANANSI_CLIENT_TOKEN'.  Both can be overridden with the defcustoms below.
;;
;; `json-parse-string' decodes an object as an alist with symbol keys, and
;; `json-serialize' encodes an alist with symbol keys, so the protocol's keys are
;; symbols here (`'hello', `'id', `'name') while the values stay strings.
;; JSON booleans are not Lisp booleans: `:json-false' is non-nil in Elisp, so
;; every boolean the client reads goes through `anansi-client-true-p'.

;;; Code:

(require 'json)
(require 'seq)
(require 'subr-x)

(define-error 'anansi-client-error "anansi client error")
(define-error 'anansi-client-command-error "anansi command refused" 'anansi-client-error)
(define-error 'anansi-client-closed "anansi client connection closed" 'anansi-client-error)

(defgroup anansi nil
  "The anansi editor client: a remote control for a live session."
  :group 'applications
  :prefix "anansi-")

(defconst anansi-client-protocol-version 1
  "The client protocol version this client speaks.

It is the `protocol' the `hello' carries and the `hello-ack' agrees to, separate
from the host/core socket's protocol version (ADR-049).")

(defconst anansi-client-version "1.1.43"
  "The version this client reports in its `hello'.")

(defconst anansi-client-name "anansi-emacs-client"
  "The name this client reports in its `hello'.")

(defcustom anansi-client-socket nil
  "Path to the core's client socket, or nil to discover it.
When nil, `ANANSI_CLIENT_SOCKET' names the socket, else `client.sock'
lives in the runtime directory (`ANANSI_RUNTIME_DIR', else
`$XDG_RUNTIME_DIR/anansi')."
  :group 'anansi
  :type '(choice (const :tag "Discover" nil) file))

(defcustom anansi-client-token-file nil
  "Path to the client token file, or nil to derive it beside the socket.
The core writes `client.token' mode 0600 beside its socket when a client
endpoint is open; this names a different file when one is needed."
  :group 'anansi
  :type '(choice (const :tag "Beside the socket" nil) file))

(defcustom anansi-client-request-timeout 5
  "Seconds to wait for a request, the handshake or a coalesced event."
  :group 'anansi
  :type 'number)

(defvar anansi-client--process nil
  "The process connected to the core, or nil.")
(defvar anansi-client--ready nil
  "Non-nil once the handshake has completed on the current connection.")
(defvar anansi-client--line-buffer ""
  "The partial line the process filter has received but not yet handled.")
(defvar anansi-client--next-id 0
  "The next request id to mint.")
(defvar anansi-client--pending nil
  "Requests waiting for an answer, a hash table from id to reply.

The value `waiting' marks a request whose answer has not arrived; a reply
alist replaces it when the core answers or the connection closes.  A table
rather than one slot lets a hook that runs while a reply is being read ask
its own question without losing the answer the outer request is waiting for.")
(defvar anansi-client--hello-done nil
  "Non-nil once the handshake has been answered or closed.")
(defvar anansi-client--hello-error nil
  "The sentence a refused or closed handshake leaves, or nil.")
(defvar anansi-client--server-name nil
  "The name the core gave itself in its `hello-ack'.")
(defvar anansi-client--server-version nil
  "The version the core reported in its `hello-ack'.")

(defvar anansi-client--state nil
  "The last chrome state the core pushed or answered.")
(defvar anansi-client--registry nil
  "The last registry the core pushed or answered.")

(defvar anansi-client-state-changed-functions nil
  "Functions called with no arguments after a `client.state' event arrives.")
(defvar anansi-client-registry-changed-functions nil
  "Functions called with no arguments after a `client.registry' event arrives.")
(defvar anansi-client-connected-functions nil
  "Functions called with no arguments after the handshake succeeds.")
(defvar anansi-client-disconnected-functions nil
  "Functions called with one argument, the sentence, when a live link closes.")

;;; Discovery

(defun anansi-client--runtime-dir ()
  (or (let ((given (getenv "ANANSI_RUNTIME_DIR")))
        (and given (> (length given) 0) given))
      (let ((xdg (getenv "XDG_RUNTIME_DIR")))
        (and xdg (> (length xdg) 0) (expand-file-name "anansi" xdg)))))

(defun anansi-client--socket-path ()
  "Return the path of the core's client socket, or nil."
  (or anansi-client-socket
      (let ((given (getenv "ANANSI_CLIENT_SOCKET")))
        (and given (> (length given) 0) given))
      (let ((dir (anansi-client--runtime-dir)))
        (and dir (expand-file-name "client.sock" dir)))))

(defun anansi-client--token-file ()
  "Return the path of the token file, or nil."
  (or anansi-client-token-file
      (let ((socket (anansi-client--socket-path)))
        (and socket (expand-file-name "client.token" (file-name-directory socket))))))

(defun anansi-client--token ()
  "Return the client handshake token, or nil."
  (or (let ((file (anansi-client--token-file)))
        (and file (file-readable-p file)
             (with-temp-buffer
               (insert-file-contents file)
               (let ((text (string-trim (buffer-string))))
                 (and (> (length text) 0) text)))))
      (let ((given (getenv "ANANSI_CLIENT_TOKEN")))
        (and given (> (length given) 0) given))))

;;; JSON helpers

(defun anansi-client-get (key alist)
  "Return the value of symbol KEY in ALIST, or nil.
The alists `json-parse-string' returns have symbol keys, so this is `assq'."
  (cdr (assq key alist)))

(defun anansi-client-true-p (value)
  "Return non-nil when JSON VALUE is true.
JSON false decodes to the symbol `:json-false', which is non-nil in
Emacs Lisp; this is the one predicate that treats it as false."
  (and value (not (eq value :json-false)) t))

(defun anansi-client-error-sentence (error)
  "Return a readable sentence for ERROR, a caught `anansi-client-error'."
  (cond
    ((eq (car error) 'anansi-client-command-error)
     (let ((kind (nth 1 error))
           (sentence (nth 2 error)))
       (if (and kind (> (length (format "%s" kind)) 0))
           (format "%s: %s" kind (or sentence ""))
         (or sentence "the anansi core refused the command"))))
    ((stringp (nth 1 error)) (nth 1 error))
    ((stringp (car error)) (car error))
    (t (error-message-string error))))

(defun anansi-client--decode (line)
  (json-parse-string line
                     :object-type 'alist
                     :array-type 'list
                     :null-object nil
                     :false-object :json-false))

(defun anansi-client--encode (message)
  (concat (json-serialize message :null-object nil :false-object :json-false)
          "\n"))

;;; Pending requests

(defun anansi-client--reset-pending ()
  "Start a fresh request table."
  (setq anansi-client--pending (make-hash-table :test 'eql)))

(unless (hash-table-p anansi-client--pending)
  (anansi-client--reset-pending))

(defun anansi-client--fail-pending (message)
  "Answer every waiting request with the closed-connection MESSAGE."
  (when (hash-table-p anansi-client--pending)
    (let (ids)
      (maphash (lambda (id reply)
                 (when (eq reply 'waiting)
                   (push id ids)))
               anansi-client--pending)
      (dolist (id ids)
        (puthash id message anansi-client--pending)))))

;;; Connecting

(defun anansi-client-connected-p ()
  "Return non-nil when the client has a live process."
  (and anansi-client--process (process-live-p anansi-client--process) t))

(defun anansi-client-disconnect ()
  "Close the connection to the core, if any."
  (when anansi-client--process
    (let ((process anansi-client--process))
      (setq anansi-client--process nil
            anansi-client--ready nil)
      (anansi-client--fail-pending
       (anansi-client--closed-message "disconnected"))
      (when (process-live-p process)
        (delete-process process))))
  (setq anansi-client--line-buffer ""))

(defun anansi-client--send (message)
  (unless (anansi-client-connected-p)
    (signal 'anansi-client-closed '("the anansi client is not connected")))
  (process-send-string anansi-client--process (anansi-client--encode message)))

(defun anansi-client--wait (predicate)
  "Wait until PREDICATE is true or `anansi-client-request-timeout' passes.
Returns the value of PREDICATE."
  (let ((deadline (+ (float-time) anansi-client-request-timeout)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output
       (and (process-live-p anansi-client--process) anansi-client--process)
       0.02))
    (funcall predicate)))

(defun anansi-client--handle-event (message)
  (let ((event (anansi-client-get 'event message)))
    (cond
      ((equal event "client.state")
       (setq anansi-client--state (anansi-client-get 'state message))
       (run-hooks 'anansi-client-state-changed-functions))
      ((equal event "client.registry")
       (setq anansi-client--registry (anansi-client-get 'registry message))
       (run-hooks 'anansi-client-registry-changed-functions)))))

(defun anansi-client--handle-hello-ack (body)
  (let ((protocol (anansi-client-get 'protocol body)))
    (setq anansi-client--hello-done t)
    (if (and (numberp protocol)
             (= protocol anansi-client-protocol-version))
        (progn
          (setq anansi-client--hello-error nil
                anansi-client--server-name (anansi-client-get 'name body)
                anansi-client--server-version (anansi-client-get 'version body)))
      (setq anansi-client--hello-error
            (format "the anansi core speaks client protocol %s, and this client speaks %s"
                    (or protocol "none")
                    anansi-client-protocol-version)))))

(defun anansi-client--handle-message (message)
  (cond
    ((assq 'hello-ack message)
     (anansi-client--handle-hello-ack (anansi-client-get 'hello-ack message)))
    ((assq 'id message)
     (let ((id (anansi-client-get 'id message)))
       (when (and (integerp id)
                  (hash-table-p anansi-client--pending)
                  (eq (gethash id anansi-client--pending 'missing) 'waiting))
         (puthash id message anansi-client--pending))))
    ((assq 'event message)
     (anansi-client--handle-event message))))

(defun anansi-client--handle-line (line)
  (condition-case err
      (anansi-client--handle-message (anansi-client--decode line))
    (error
     (message "anansi: ignored a message this client could not read: %s"
              (error-message-string err)))))

(defun anansi-client--filter (_process chunk)
  (setq anansi-client--line-buffer (concat anansi-client--line-buffer chunk))
  (let ((lines (split-string anansi-client--line-buffer "\n")))
    (setq anansi-client--line-buffer (car (last lines)))
    (dolist (line (butlast lines))
      (unless (string-blank-p line)
        (anansi-client--handle-line line)))))

(defun anansi-client--closed-message (event)
  (list (cons 'ok :json-false)
        (cons 'error
              (list (cons 'kind "closed")
                    (cons 'message
                          (format "the anansi core closed the connection: %s"
                                  (string-trim (or event ""))))))))

(defun anansi-client--sentinel (process event)
  (when (and (eq process anansi-client--process)
             (not (process-live-p process)))
    (setq anansi-client--process nil)
    (let ((sentence (format "the anansi core closed the connection: %s"
                            (string-trim (or event ""))))
          (was-ready anansi-client--ready))
      (setq anansi-client--ready nil)
      (unless anansi-client--hello-done
        (setq anansi-client--hello-done t
              anansi-client--hello-error
              (format "the anansi core closed the connection during the handshake: %s"
                      (string-trim (or event "")))))
      (anansi-client--fail-pending (anansi-client--closed-message event))
      (when was-ready
        (run-hook-with-args 'anansi-client-disconnected-functions sentence)))))

(defun anansi-client-connect (&optional socket token)
  "Connect to the core's client endpoint and complete the handshake.
SOCKET and TOKEN override the discovered path and token.  Signals
`anansi-client-error' when the path or token is absent, the socket cannot
be opened, or the handshake is refused."
  (anansi-client-disconnect)
  (let ((path (or socket (anansi-client--socket-path)))
        (secret (or token (anansi-client--token))))
    (unless path
      (signal 'anansi-client-error
              '("no anansi client socket path: set `anansi-client-socket' or ANANSI_CLIENT_SOCKET, or run a session with the client row on")))
    (unless secret
      (signal 'anansi-client-error
              '("no anansi client token: the session must have the client endpoint open and publish client.token")))
    (setq anansi-client--line-buffer ""
          anansi-client--hello-done nil
          anansi-client--hello-error nil
          anansi-client--server-name nil
          anansi-client--server-version nil
          anansi-client--state nil
          anansi-client--registry nil
          anansi-client--ready nil)
    (anansi-client--reset-pending)
    (condition-case err
        (setq anansi-client--process
              (make-network-process :name "anansi-client"
                                    :buffer nil
                                    :family 'local
                                    :service path
                                    :coding 'utf-8-unix
                                    :filter #'anansi-client--filter
                                    :sentinel #'anansi-client--sentinel
                                    :noquery t))
      (error
       (signal 'anansi-client-error
               (list (format "the anansi client socket %s could not be opened: %s"
                             path (error-message-string err))))))
    (condition-case err
        (anansi-client--send
         (list (cons 'hello
                     (list (cons 'protocol anansi-client-protocol-version)
                           (cons 'name anansi-client-name)
                           (cons 'version anansi-client-version)
                           (cons 'token secret)))))
      (error
       (anansi-client-disconnect)
       (signal 'anansi-client-error
               (list (format "the handshake could not be sent to %s: %s"
                             path (error-message-string err))))))
    (unless (anansi-client--wait (lambda () anansi-client--hello-done))
      (anansi-client-disconnect)
      (signal 'anansi-client-error '("the anansi core did not answer the handshake in time")))
    (when anansi-client--hello-error
      (let ((sentence anansi-client--hello-error))
        (anansi-client-disconnect)
        (signal 'anansi-client-error (list sentence))))
    (setq anansi-client--ready t)
    (run-hooks 'anansi-client-connected-functions)
    t))

(defun anansi-client-ensure-connection ()
  "Return the live process, connecting when necessary."
  (unless (anansi-client-connected-p)
    (anansi-client-connect))
  anansi-client--process)

(defun anansi-client-reconnect ()
  "Drop the current connection and connect again."
  (interactive)
  (anansi-client-disconnect)
  (anansi-client-connect)
  (when (called-interactively-p 'interactive) (message "anansi: reconnected")))

(defun anansi-client-server-name ()
  "Return the name the core gave itself in its `hello-ack', or nil."
  anansi-client--server-name)

(defun anansi-client-server-version ()
  "Return the version the core reported in its `hello-ack', or nil."
  anansi-client--server-version)

;;; Requests

(defun anansi-client-request (method &optional params)
  "Send a request for METHOD with PARAMS and return its value.
Signals `anansi-client-command-error' with the core's kind and sentence when the
core refuses, and `anansi-client-error' on a timeout or a closed connection."
  (anansi-client-ensure-connection)
  (let* ((id (setq anansi-client--next-id (1+ anansi-client--next-id)))
         (message (list (cons 'id id)
                        (cons 'method method)
                        (cons 'params params))))
    (puthash id 'waiting anansi-client--pending)
    (condition-case err
        (anansi-client--send message)
      (anansi-client-closed
       (remhash id anansi-client--pending)
       (signal 'anansi-client-closed (cdr err)))
      (error
       (remhash id anansi-client--pending)
       (signal 'anansi-client-error (list (error-message-string err)))))
    (unless (anansi-client--wait
             (lambda ()
               (not (eq (gethash id anansi-client--pending 'waiting) 'waiting))))
      (remhash id anansi-client--pending)
      (signal 'anansi-client-error
              (list (format "the anansi core did not answer %s in time" method))))
    (let ((reply (gethash id anansi-client--pending)))
      (remhash id anansi-client--pending)
      (if (anansi-client-true-p (anansi-client-get 'ok reply))
          (anansi-client-get 'value reply)
        (let* ((error (anansi-client-get 'error reply))
               (kind (anansi-client-get 'kind error))
               (sentence (anansi-client-get 'message error)))
          (signal 'anansi-client-command-error (list kind sentence)))))))

(defun anansi-client-state (&optional force)
  "Return the chrome state from the core.
With FORCE non-nil ask the core; otherwise answer the last state the core
pushed or fetched, asking only when there is none yet."
  (when (or force (null anansi-client--state))
    (setq anansi-client--state (anansi-client-request "client.state")))
  anansi-client--state)

(defun anansi-client-registry (&optional force)
  "Return the command registry from the core.
With FORCE non-nil ask the core; otherwise answer the last registry the core
pushed or fetched, asking only when there is none yet."
  (when (or force (null anansi-client--registry))
    (setq anansi-client--registry (anansi-client-request "client.registry")))
  anansi-client--registry)

(defun anansi-client-command (name &optional arguments)
  "Run command NAME in the live session.
ARGUMENTS is a list of values for a command that asks for them; omit it for a
command that asks nothing.  Returns the core's value, or signals
`anansi-client-command-error' with the core's kind and sentence."
  (let ((params (if arguments
                    (list (cons 'name name)
                          (cons 'arguments (vconcat arguments)))
                  (list (cons 'name name)))))
    (anansi-client-request "client.command" params)))

(defun anansi-client-search (query &optional sources)
  "Search the session for QUERY and return its rows.
SOURCES is an optional list of \"history\", \"bookmark\" or \"buffer\"; an absent
or empty list searches all three."
  (let ((params (list (cons 'query query))))
    (when sources
      (setq params (append params (list (cons 'sources (vconcat sources))))))
    (anansi-client-request "client.search" params)))

;;; Reading the projections

(defun anansi-client-state-workspace (state)
  "Return STATE's workspace object, or nil."
  (anansi-client-get 'workspace state))

(defun anansi-client-state-frame (state)
  "Return STATE's frame object, or nil."
  (anansi-client-get 'frame state))

(defun anansi-client-state-windows (state)
  "Return STATE's frame windows, or nil."
  (anansi-client-get 'windows (anansi-client-state-frame state)))

(defun anansi-client-state-tabs (state)
  "Return STATE's workspace tabs, or nil."
  (anansi-client-get 'tabs (anansi-client-state-workspace state)))

(defun anansi-client-state-active-tab (state)
  "Return STATE's active tab id, or nil."
  (anansi-client-get 'active (anansi-client-state-workspace state)))

(defun anansi-client-state-tab (state id)
  "Return the tab object of STATE whose id is ID, or nil."
  (seq-find (lambda (tab)
              (equal (anansi-client-get 'id tab) id))
            (anansi-client-state-tabs state)))

(defun anansi-client-state-active-tab-object (state)
  "Return the tab object STATE marks active, or nil."
  (let ((active (anansi-client-state-active-tab state)))
    (and active (anansi-client-state-tab state active))))

(defun anansi-client-state-buffers (state)
  "Return STATE's buffers, or nil."
  (anansi-client-get 'buffers state))

(defun anansi-client-state-buffer (state id)
  "Return the buffer object of STATE whose id is ID, or nil."
  (seq-find (lambda (buffer)
              (equal (anansi-client-get 'id buffer) id))
            (anansi-client-state-buffers state)))

(defun anansi-client-state-focused-buffer (state)
  "Return STATE's focused buffer id, or nil."
  (anansi-client-get 'focus (anansi-client-state-frame state)))

(defun anansi-client-state-focused-buffer-object (state)
  "Return the buffer object for STATE's focused buffer, or nil."
  (let ((focus (anansi-client-state-focused-buffer state)))
    (and focus
         (anansi-client-state-buffer state focus))))

(defun anansi-client-state-focused-window (state)
  "Return the window object STATE marks focused, or nil."
  (seq-find (lambda (window)
              (anansi-client-true-p (anansi-client-get 'focus window)))
            (anansi-client-state-windows state)))

(defun anansi-client-state-mode-line-spans (state)
  "Return STATE's mode-line spans, a list of alists."
  (anansi-client-get 'mode-line state))

(defun anansi-client-state-mode-line-text (state)
  "Return STATE's mode line as one line of text."
  (mapconcat (lambda (span) (or (anansi-client-get 'text span) ""))
             (anansi-client-state-mode-line-spans state)
             "  "))

(defun anansi-client-state-echo (state)
  "Return STATE's echo rows, or nil."
  (or (anansi-client-get 'echo state) nil))

(defun anansi-client-state-prompt (state)
  "Return STATE's prompt projection, or nil."
  (anansi-client-get 'prompt state))

(defun anansi-client-state-prompt-open-p (state)
  "Return non-nil when STATE's prompt is open."
  (let ((prompt (anansi-client-state-prompt state)))
    (and prompt (anansi-client-true-p (anansi-client-get 'open prompt)))))

(defun anansi-client-state-prompt-rows (state)
  "Return STATE's open prompt rows, or nil."
  (let ((prompt (anansi-client-state-prompt state)))
    (and (anansi-client-true-p (anansi-client-get 'open prompt))
         (anansi-client-get 'rows prompt))))

(defun anansi-client-registry-commands (registry)
  "Return REGISTRY's command objects, or nil."
  (anansi-client-get 'commands registry))

(defun anansi-client-registry-command-names (registry)
  "Return REGISTRY's command names, in the order the core published them."
  (mapcar (lambda (command) (anansi-client-get 'name command))
          (anansi-client-registry-commands registry)))

(defun anansi-client-registry-command (registry name)
  "Return the command object named NAME in REGISTRY, or nil."
  (seq-find (lambda (command)
              (equal (anansi-client-get 'name command) name))
            (anansi-client-registry-commands registry)))

(defun anansi-client-registry-keymap (registry)
  "Return REGISTRY's keymap object, or nil."
  (anansi-client-get 'keymap registry))

(defun anansi-client-registry-mode (registry)
  "Return the keymap mode name REGISTRY carries, or nil."
  (anansi-client-get 'mode (anansi-client-registry-keymap registry)))

(defun anansi-client-registry-bindings (registry)
  "Return REGISTRY's key bindings, a list of alists."
  (anansi-client-get 'bindings (anansi-client-registry-keymap registry)))

(defun anansi-client-registry-keys (registry command-name)
  "Return the keys REGISTRY's keymap binds to COMMAND-NAME, or nil."
  (mapcar (lambda (binding) (anansi-client-get 'key binding))
          (seq-filter (lambda (binding)
                        (equal (anansi-client-get 'command binding) command-name))
                      (anansi-client-registry-bindings registry))))

;;; Rendering the state

(defun anansi-client-format-tab (tab)
  "Return TAB, a `client.state' tab, as one line of text."
  (let ((depth (or (anansi-client-get 'depth tab) 0))
        (active (anansi-client-true-p (anansi-client-get 'active tab)))
        (pinned (anansi-client-true-p (anansi-client-get 'pinned tab)))
        (id (anansi-client-get 'id tab))
        (title (or (anansi-client-get 'title tab) ""))
        (url (or (anansi-client-get 'url tab) ""))
        (lifecycle (or (anansi-client-get 'lifecycle tab) "")))
    (format "%s%s%s#%s %s  %s [%s]"
            (make-string (* 2 depth) ?\s)
            (if active "> " "  ")
            (if pinned "* " "  ")
            id title url lifecycle)))

(defun anansi-client-format-buffer (buffer)
  "Return BUFFER, a `client.state' buffer, as one line of text."
  (format "  %s%s %s  %s [%s]"
          (if (anansi-client-true-p (anansi-client-get 'focused buffer)) "> " "  ")
          (or (anansi-client-get 'id buffer) "")
          (or (anansi-client-get 'title buffer) "")
          (or (anansi-client-get 'url buffer) "")
          (or (anansi-client-get 'load-state buffer) "")))

(defun anansi-client-format-prompt (prompt)
  "Return PROMPT, a `client.state' prompt with `open' true, as text."
  (let* ((title (or (anansi-client-get 'title prompt) ""))
         (input (or (anansi-client-get 'input prompt) ""))
         (selected (anansi-client-get 'selected prompt))
         (total (or (anansi-client-get 'total prompt) 0))
         (rows (anansi-client-get 'rows prompt)))
    (concat
     (format "Prompt: %s\n  input: %s (%s/%s)\n"
             title input
             (if (numberp selected) (1+ selected) 0)
             (if (numberp total) total 0))
     (mapconcat (lambda (row)
                  (format "  %s  %s  %s"
                          (or (anansi-client-get 'title row) "")
                          (or (anansi-client-get 'detail row) "")
                          (or (anansi-client-get 'annotation row) "")))
                rows
                "\n"))))

(defun anansi-client-format-state (state)
  "Return STATE, a `client.state' value, rendered as readable text."
  (if (null state)
      "No session state yet.\n"
    (let* ((echo (anansi-client-state-echo state))
           (prompt (anansi-client-state-prompt state))
           (tabs (anansi-client-state-tabs state))
           (buffers (anansi-client-state-buffers state)))
      (concat
       (format "Mode line: %s\n" (anansi-client-state-mode-line-text state))
       (when (> (length echo) 0)
         (concat "Echo:\n"
                 (mapconcat (lambda (line) (format "  %s" line)) echo "\n")
                 "\n"))
       "Tabs:\n"
       (mapconcat #'anansi-client-format-tab tabs "\n")
       "\nBuffers:\n"
       (mapconcat #'anansi-client-format-buffer buffers "\n")
       "\n"
       (when (and prompt (anansi-client-true-p (anansi-client-get 'open prompt)))
         (concat (anansi-client-format-prompt prompt) "\n"))))))

(defun anansi-client-cached-state ()
  "Return the last chrome state the core pushed or fetched, or nil."
  anansi-client--state)

(defun anansi-client-cached-registry ()
  "Return the last registry the core pushed or fetched, or nil."
  anansi-client--registry)

(provide 'anansi-client)
;;; anansi-client.el ends here
