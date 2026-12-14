;; anansi -- the proxy contexts a page's network route can take
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The core half of M5-04: a proxy context as a value, and the one conversion
;; from it to the protocol's `view.command proxy' arguments.
;;
;; *A context is the core's, the request context is the engine's.*  The core
;; decides which route a buffer's page should take -- direct, an HTTP or HTTPS
;; proxy, a SOCKS5 proxy, or Tor -- and the engine decides whether it can give
;; one view its own request context.  The protocol carries the transport, not
;; the reason: Tor is a SOCKS5 endpoint at a known address, so a Tor context
;; crosses to the engine as `socks5' and the engine never has to know what Tor
;; is.  The stored context keeps the name `tor', because that is what the person
;; asked for and what a report should say.
;;
;; *A context is validated here, once.*  A host and a port are checked by the
;; constructor, so every reader downstream -- the session, the host, an engine
;; adapter -- can rely on a whole port and a bare host.  The host never contains
;; a scheme, a path or a port of its own: those are separate fields because a
;; proxy endpoint is not a URL.
;;
;; *Tor is an endpoint, not a switch.*  `proxy-tor-context' defaults to
;; 127.0.0.1:9050, the address a Tor daemon listens on; a caller can name another
;; endpoint (a Tor Browser's 9150, or a daemon on another machine) without a
;; second kind.  An unreachable endpoint is not a validation failure: the engine
;; reports it when a page is actually loaded, and this module opens no socket.
;;
;; Nothing here reads a file, names an environment variable or asks the engine
;; anything (invariants 6 and 12).

(define-module (anansi proxy)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 format)
  #:export (proxy-kinds
            proxy-context?
            proxy-context-kind
            proxy-context-host
            proxy-context-port
            proxy-context-direct?
            proxy-context-description
            make-proxy-context
            proxy-direct-context
            proxy-tor-context
            proxy-context-arguments))

;; Raise the proxy model's own refusal.  The key is separate from the session's
;; and the engine's, so a bad endpoint is a value error and not a command one.
(define (refuse procedure message . arguments)
  (apply scm-error 'proxy-error procedure message arguments (list #f)))

;; The kinds a context can have.  `tor' is the core's name for a SOCKS5 endpoint
;; chosen for Tor; `socks5' is the same transport chosen for another reason.  The
;; protocol's spelling is a separate list (`proxy-context-arguments' maps the
;; two), because a wire value and a user-facing kind are not the same vocabulary.
(define proxy-kinds '(direct http https socks5 tor))

;; One proxy context: the kind, and the endpoint for every kind but direct.
;;
;; A direct context keeps an empty host and a zero port rather than #f: every
;; context then answers the same three accessors, and a caller that prints one
;; does not have to test the kind before asking for its endpoint.
(define-record-type <proxy-context>
  (%make-proxy-context kind host port)
  %proxy-context?
  (kind %proxy-context-kind)
  (host %proxy-context-host)
  (port %proxy-context-port))

(define (proxy-context? value)
  "Return @code{#t} when @var{value} is a proxy context."
  (%proxy-context? value))

(define (proxy-context-kind context)
  "Return @var{context}'s kind: @code{socks5} or another route the engine names."
  (%proxy-context-kind context))

(define (proxy-context-host context)
  "Return the host @var{context}'s proxy runs on."
  (%proxy-context-host context))

(define (proxy-context-port context)
  "Return the port @var{context}'s proxy listens on."
  (%proxy-context-port context))

;; The host of a proxy, as a bare name or address: no scheme, no path and no
;; port.  Checking it here is what lets `proxy-context-arguments' put it in a
;; protocol field without escaping anything.
(define (check-proxy-host procedure host)
  (unless (string? host)
    (refuse procedure "a proxy host is a string, not ~s" host))
  (when (or (string-null? host)
          (string-any (lambda (character)
                        (or (char-whitespace? character)
                          (char=? character #\/)
                          (char=? character #\:)))
                      host))
    (refuse procedure
            (string-append "a proxy host is a bare name or address, not ~s; "
                           "its port has its own field")
            host))
  host)

;; A port is an exact whole number from 1 to 65535.  An inexact 9050.0 is
;; refused rather than coerced: a value that came from a JSON reader as a float
;; would otherwise be a port this module could not promise to spell the same way
;; twice.
(define (check-proxy-port procedure port)
  (unless (and (integer? port) (exact? port) (>= port 1) (<= port 65535))
    (refuse procedure "a proxy port is a whole number from 1 to 65535, not ~s" port))
  port)

(define* (make-proxy-context #:key (kind 'direct) (host "127.0.0.1") (port 9050))
  "Return a proxy context of @var{kind} at @var{host}:@var{port}.

@var{kind} is one of @code{proxy-kinds}.  @code{direct} has no endpoint: its
host is the empty string and its port is zero, whatever was passed.  Every other
kind needs a bare host (no scheme, path or colon) and a whole port from 1 to
65535; a bad one is refused here, once, so a reader downstream never has to
check it again.

The default endpoint is the Tor daemon's @code{127.0.0.1:9050}, which is why
@code{(make-proxy-context #:kind 'tor)} is the ordinary Tor context.  A caller
that wants a Tor Browser's endpoint, or a daemon on another machine, passes its
own @var{host} and @var{port}."
  (unless (memq kind proxy-kinds)
    (refuse 'make-proxy-context
            "a proxy kind is one of ~s, not ~s"
            proxy-kinds
            kind))
  (if (eq? kind 'direct)
    (%make-proxy-context 'direct "" 0)
    (%make-proxy-context kind
                         (check-proxy-host 'make-proxy-context host)
                         (check-proxy-port 'make-proxy-context port))))

(define (proxy-direct-context)
  "Return the context that uses the engine's own route to the network.

It is the same value as @code{(make-proxy-context #:kind 'direct)}, named for
the place it is used: clearing a proxy is choosing this context."
  (make-proxy-context #:kind 'direct))

(define* (proxy-tor-context #:key (host "127.0.0.1") (port 9050))
  "Return a Tor context, by default at @var{host}:@var{port} @code{127.0.0.1:9050}.

Tor is reached over SOCKS5, so the context's kind is @code{tor} and its wire
arguments say @code{socks5}: the name is the person's and the transport is the
engine's.  The endpoint is not probed; a Tor daemon that is not running is the
engine's failure to report when a page loads, not a validation error here."
  (make-proxy-context #:kind 'tor #:host host #:port port))

(define (proxy-context-direct? context)
  "Return @code{#t} when @var{context} is the engine's direct route.

A direct context has no endpoint, so this is also the test for whether the host
and port accessors have anything to say."
  (unless (proxy-context? context)
    (refuse 'proxy-context-direct?
            "a proxy context is what make-proxy-context answers, not ~s"
            context))
  (eq? (proxy-context-kind context) 'direct))

(define (proxy-context-description context)
  "Return a sentence fragment that names @var{context}'s route.

It is what a command echoes and what a report can show: @code{a direct
connection}, @code{Tor through SOCKS5 at 127.0.0.1:9050}, @code{an HTTP proxy at
proxy.example:8080}.  The fragment is lowercase and has no final stop, so a
caller can put it after its own words."
  (unless (proxy-context? context)
    (refuse 'proxy-context-description
            "a proxy context is what make-proxy-context answers, not ~s"
            context))
  (let ((host (proxy-context-host context))
        (port (proxy-context-port context)))
    (case (proxy-context-kind context)
      [(direct) "a direct connection"]
      [(tor) (format #f "Tor through SOCKS5 at ~a:~a" host port)]
      [(http) (format #f "an HTTP proxy at ~a:~a" host port)]
      [(https) (format #f "an HTTPS proxy at ~a:~a" host port)]
      [(socks5) (format #f "a SOCKS5 proxy at ~a:~a" host port)]
      [else (refuse 'proxy-context-description
                    "the proxy context has the unknown kind ~s"
                    (proxy-context-kind context))])))

(define (proxy-context-arguments context)
  "Return @var{context} as the arguments of a protocol @code{view.command proxy}.

The answer is an alist the session hands to the host: one entry naming the
@code{kind} for the direct route, and @code{kind}, @code{host} and @code{port}
for a proxy.  A Tor context is sent as @code{socks5}: Tor is not a scheme an
engine implements, and the endpoint it is told is the one this context holds.

The alist is fresh on every call, so a caller can add to it without changing the
context or another caller's request."
  (unless (proxy-context? context)
    (refuse 'proxy-context-arguments
            "a proxy context is what make-proxy-context answers, not ~s"
            context))
  (if (proxy-context-direct? context)
    (list (cons "kind" "direct"))
    (list (cons "kind" (if (eq? (proxy-context-kind context) 'tor)
                         "socks5"
                         (symbol->string (proxy-context-kind context))))
          (cons "host" (proxy-context-host context))
          (cons "port" (proxy-context-port context)))))
