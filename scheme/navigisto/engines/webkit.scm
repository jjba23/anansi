;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; WebKit is driven by WebKitWebDriver, which is part of WebKitGTK and is
;;; the driver every WebKit application on this computer already ships
;;; with.  There is nothing WebKit-specific in this file except the name
;;; of the program and the browser capabilities it needs, which is what
;;; makes the driver shared rather than copied.

;;; Code:

(define-module (navigisto engines webkit)
  #:use-module (navigisto engine)
  #:use-module (navigisto engines webdriver)
  #:export (make-webkit-engine))

(define* (make-webkit-engine #:key (driver "WebKitWebDriver")
                             (browser "MiniBrowser")
                             (binary #f)
                             (timeout 100))
  "Return the WebKit engine, drawn by WebKitWebDriver.

WebKitWebDriver starts a browser rather than drawing one itself, so the
session names the browser it is allowed to start: a session with no
browser name started none, and waited.  A binary is only passed when a
person names one, because a path guessed for another installation is a
path that installation does not have."
  (let ((options (append (list (cons 'args (vector "--automation")))
                         (if binary
                           (list (cons 'binary binary))
                           '()))))
    (make-webdriver-engine #:name 'webkit
                           #:driver driver
                           #:capabilities (list (cons 'browserName browser)
                                                (cons 'webkitgtk:browserOptions
                                                      options))
                           #:timeout timeout)))
