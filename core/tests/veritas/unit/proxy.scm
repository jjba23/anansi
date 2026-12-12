;; anansi -- the proxy contexts, spec for `(anansi proxy)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec for M5-04's engine-neutral half: a context is a validated value,
;; Tor is a SOCKS5 endpoint with a name of its own, and the protocol spelling
;; never sends an engine a scheme it does not implement.  No engine, socket or
;; Tor daemon is involved: the model is the whole subject.

(define-module (veritas unit proxy)
  #:use-module (veritas veritas)
  #:use-module (anansi proxy)
  #:use-module (ice-9 format)
  #:export (spec))

;; The sentence a `proxy-error' names, or #f when THUNK raised none.
(define (proxy-refusal-message thunk)
  (catch 'proxy-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

(define proxy-suite
  (suite
    "the proxy contexts (M5-04)"
    (test "the five kinds are named and direct has no endpoint"
      (assert-equal #:expect '(direct http https socks5 tor)
        #:got proxy-kinds
        #:name "the vocabulary is closed")
      (let ((direct (proxy-direct-context)))
        (assert-true (proxy-context-direct? direct)
          #:name "the direct context is direct")
        (assert-equal #:expect "" #:got (proxy-context-host direct)
          #:name "and has no host")
        (assert-equal #:expect 0 #:got (proxy-context-port direct)
          #:name "and no port")))

    (test "Tor is a named SOCKS5 endpoint, at 9050 by default"
      (let ((tor (proxy-tor-context)))
        (assert-equal #:expect 'tor #:got (proxy-context-kind tor)
          #:name "the stored kind is the person's name for it")
        (assert-equal #:expect "127.0.0.1" #:got (proxy-context-host tor)
          #:name "the default host is the daemon's")
        (assert-equal #:expect 9050 #:got (proxy-context-port tor)
          #:name "on the daemon's port")
        (assert-equal #:expect "Tor through SOCKS5 at 127.0.0.1:9050"
          #:got (proxy-context-description tor)
          #:name "the description says both the name and the transport")
        (assert-equal #:expect '(("kind" . "socks5")
                                 ("host" . "127.0.0.1")
                                 ("port" . 9050))
          #:got (proxy-context-arguments tor)
          #:name "the wire carries the transport, not the reason for it")))

    (test "a Tor context can name another endpoint without a second kind"
      (let ((tor (proxy-tor-context #:host "192.0.2.10" #:port 9150)))
        (assert-equal #:expect 'tor #:got (proxy-context-kind tor)
          #:name "it is still a Tor context")
        (assert-equal #:expect "192.0.2.10" #:got (proxy-context-host tor)
          #:name "with the endpoint the caller named")
        (assert-equal #:expect 9150 #:got (proxy-context-port tor)
          #:name "including the Tor Browser's usual port")))

    (test "a proxy host is bare and a port is a whole number in range"
      (assert-matches #:pattern (make-regexp "bare name or address")
        #:got (proxy-refusal-message
               (lambda () (make-proxy-context #:kind 'socks5
                                              #:host "127.0.0.1:9050"
                                              #:port 9050)))
        #:name "a host with a port in it is refused")
      (assert-matches #:pattern (make-regexp "bare name or address")
        #:got (proxy-refusal-message
               (lambda () (make-proxy-context #:kind 'http
                                              #:host "http://proxy.example"
                                              #:port 8080)))
        #:name "a scheme or path is not a host")
      (assert-matches #:pattern (make-regexp "whole number from 1 to 65535")
        #:got (proxy-refusal-message
               (lambda () (make-proxy-context #:kind 'socks5 #:port 0)))
        #:name "port zero is refused")
      (assert-matches #:pattern (make-regexp "whole number from 1 to 65535")
        #:got (proxy-refusal-message
               (lambda () (make-proxy-context #:kind 'socks5 #:port 65536)))
        #:name "a port above the TCP range is refused")
      (assert-matches #:pattern (make-regexp "whole number from 1 to 65535")
        #:got (proxy-refusal-message
               (lambda () (make-proxy-context #:kind 'socks5 #:port 9050.0)))
        #:name "an inexact port is refused rather than coerced")
      (assert-matches #:pattern (make-regexp "proxy kind is one of")
        #:got (proxy-refusal-message
               (lambda () (make-proxy-context #:kind 'ftp)))
        #:name "a scheme the protocol does not have is refused"))

    (test "the protocol spelling maps each real scheme to itself"
      (assert-equal #:expect '(("kind" . "direct"))
        #:got (proxy-context-arguments (proxy-direct-context))
        #:name "direct has one field")
      (for-each
       (lambda (kind)
         (assert-equal #:expect (symbol->string kind)
           #:got (assoc-ref (proxy-context-arguments
                             (make-proxy-context #:kind kind
                                                 #:host "proxy.example"
                                                 #:port 8080))
                            "kind")
           #:name "the wire kind is the context's"))
       '(http https socks5)))

    (test "a description names the route a person chose"
      (assert-equal #:expect "a direct connection"
        #:got (proxy-context-description (proxy-direct-context))
        #:name "direct is described as one")
      (assert-equal #:expect "an HTTP proxy at proxy.example:8080"
        #:got (proxy-context-description
               (make-proxy-context #:kind 'http
                                   #:host "proxy.example"
                                   #:port 8080))
        #:name "an HTTP proxy says so")
      (assert-equal #:expect "an HTTPS proxy at proxy.example:443"
        #:got (proxy-context-description
               (make-proxy-context #:kind 'https
                                   #:host "proxy.example"
                                   #:port 443))
        #:name "and so does an HTTPS one")
      (assert-equal #:expect "a SOCKS5 proxy at 127.0.0.1:1080"
        #:got (proxy-context-description
               (make-proxy-context #:kind 'socks5
                                   #:host "127.0.0.1"
                                   #:port 1080))
        #:name "a SOCKS5 proxy names its transport"))))

(define (spec)
  (veritas-run proxy-suite))
