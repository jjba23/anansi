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

(define* (make-webkit-engine #:key (driver "WebKitWebDriver") (timeout 100))
  "Return the WebKit engine, drawn by WebKitWebDriver.

WebKit's driver is asked for no capabilities at all, because a
capability a driver does not know is a session it refuses to open, and
the page a browser draws is the same page whether its window is
headless or not.  WebKitWebDriver reads `-p PORT' rather than a port
of its own, and a browser that appended a bare number to it would be one
that WebKit refused to start."
  (make-webdriver-engine #:name 'webkit
                         #:driver driver
                         #:capabilities '()
                         #:timeout timeout))
