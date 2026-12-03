;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Ladybird answers the same W3C WebDriver that WebKit does, with its
;;; own program and its own flag to be asked to listen.  That is the whole
;;; difference between this file and the WebKit one, which is what "the
;;; engine is a choice" means: a new engine is a new driver and not a new
;;; browser.

;;; Code:

(define-module (navigisto engines ladybird)
  #:use-module (navigisto engine)
  #:use-module (navigisto engines webdriver)
  #:export (make-ladybird-engine))

(define* (make-ladybird-engine #:key (driver "WebDriver")
                               (arguments '("--headless"
                                            "--listen-address" "127.0.0.1"
                                            "--port"))
                               (timeout 200))
  "Return the Ladybird engine, drawn by the WebDriver program it ships.

Ladybird's WebDriver is a separate program from its browser, started as
`WebDriver --headless --listen-address 127.0.0.1 --port 4444', which is
why the program here is `WebDriver' and not `ladybird'.  It is given
longer to answer than WebKit is, because a browser that has never been
opened on a computer takes longer to start than one that is already part
of the desktop."
  (make-webdriver-engine #:name 'ladybird
                         #:driver driver
                         #:arguments arguments
                         #:capabilities '()
                         #:timeout timeout))
