;; anansi -- the ad-block filter-list compiler, spec for `(anansi adblock)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The compiler is the whole ad-blocking decision (ADR-103): standard filter
;; lists in, engine-neutral policy rules out.  These tests pin the contract the
;; host relies on -- what is compiled, how exceptions resolve, how redundant
;; subdomains collapse -- and, just as important, what is *not* compiled: an
;; option, path, wildcard, site-scoped selector or scriptlet is counted under its
;; named reason rather than widened into a host block or silently dropped.
;;
;; Nothing here opens a file, starts a process or needs an engine: the input is
;; text and the output is a value and two rule lists.

(define-module (veritas unit adblock)
  #:use-module (veritas veritas)
  #:use-module (anansi adblock)
  #:use-module (json)
  #:export (spec))

(define adblock-suite
  (suite "ad blocking: standard filter lists compiled to engine-neutral rules"
    (test "an empty list compiles to nothing"
      (let ((compiled (adblock-compile '())))
        (assert-true (adblock-compilation? compiled)
          #:name "the answer is a compilation")
        (assert-equal #:expect '()
          #:got (adblock-block-hosts compiled)
          #:name "no block hosts")
        (assert-equal #:expect '()
          #:got (adblock-allow-hosts compiled)
          #:name "no exceptions")
        (assert-equal #:expect '()
          #:got (adblock-hide-selectors compiled)
          #:name "no selectors")
        (assert-equal #:expect '()
          #:got (adblock-skipped compiled)
          #:name "and nothing skipped")
        (assert-equal #:expect '()
          #:got (adblock-intercept-rules compiled)
          #:name "no intercept rules")
        (assert-equal #:expect '()
          #:got (adblock-content-rules compiled)
          #:name "and no content rule")))

    (test "hosts-file lines and bare hostnames become block hosts"
      (let ((compiled
             (adblock-compile
              (list (string-append
                     "# hosts file header\n"
                     "0.0.0.0 Ads.Example.com   # an inline comment\n"
                     "127.0.0.1 tracker.example.org localhost\n"
                     "::1 metrics.example.net\n"
                     ":: localhost\n"
                     "0.0.0.0 ads.example.com\n"
                     "bare.example.io\n")))))
        (assert-equal #:expect '("ads.example.com" "bare.example.io"
                                 "metrics.example.net" "tracker.example.org")
          #:got (adblock-block-hosts compiled)
          #:name "lower-cased, sorted, duplicate-free, with localhost ignored")
        (assert-equal #:expect '()
          #:got (adblock-skipped compiled)
          #:name "a well-formed hosts file skips nothing")))

    (test "anchored host rules compile, and unsupported network forms are counted"
      (let ((compiled
             (adblock-compile
              (list (string-append
                     "! EasyList-style comments are ignored\n"
                     "[Adblock Plus 2.0]\n"
                     "||ads.example.com^\n"
                     "||CDN.Example.COM^\n"
                     "||tracker.example.org^\n"
                     "||allowed.example.com^\n"
                     "@@||allowed.example.com^\n"
                     "||cdn.example.net/ads.js\n"
                     "||metrics.example.com^$third-party\n"
                     "||url.example.com^$script,image\n"
                     "/ads[0-9]+\\.js/\n"
                     "||*.wild.example^\n"
                     "||example.com^|\n"
                     "0.0.0.0 bad_host.example\n")))))
        (assert-equal #:expect '("ads.example.com" "cdn.example.com"
                                 "tracker.example.org")
          #:got (adblock-block-hosts compiled)
          #:name "only the options-free host anchors block, and the exception wins")
        (assert-equal #:expect '("allowed.example.com")
          #:got (adblock-allow-hosts compiled)
          #:name "the host-level exception is kept as an allowed host")
        (assert-equal #:expect '((option . 2) (path . 1) (pattern . 3)
                                 (invalid . 1))
          #:got (adblock-skipped compiled)
          #:name "every left-out rule is counted under its named reason")))

    (test "exceptions win over overlapping block rules at any host level"
      (let ((compiled
             (adblock-compile
              (list (string-append
                     "||example.com^\n"
                     "||ads.example.com^\n"
                     "||other.example.com^\n"
                     "||sub.example.com^\n"
                     "@@||sub.example.com^\n"
                     "||unrelated.example.net^\n"
                     "||keep.sub.example.com^\n")))))
        (assert-equal #:expect '("ads.example.com" "other.example.com"
                                 "unrelated.example.net")
          #:got (adblock-block-hosts compiled)
          #:name "a parent of an allowed host is dropped, siblings and cousins stay")
        (assert-equal #:expect '("sub.example.com")
          #:got (adblock-allow-hosts compiled)
          #:name "the exception is listed once")))

    (test "redundant subdomains collapse into their blocked parent"
      (let ((compiled
             (adblock-compile
              (list (string-append
                     "||example.com^\n"
                     "||ads.example.com^\n"
                     "||cdn.example.com^\n"
                     "||notexample.com^\n"
                     "||sub.notexample.com^\n")))))
        (assert-equal #:expect '("example.com" "notexample.com")
          #:got (adblock-block-hosts compiled)
          #:name "a subdomain pattern is dropped when its parent already matches it")))

    (test "generic cosmetic rules compile to a hidden CSS sheet, scoped ones are skipped"
      (let* ((compiled
              (adblock-compile
               (list (string-append
                      "##.ad-banner\n"
                      "##div[data-ad]\n"
                      "##.ad-banner\n"
                      "##+js(set-constant, ads, false)\n"
                      "example.com##.only-there\n"
                      "~example.com##.negated\n"
                      "example.com#@#.ad-banner\n"
                      "#?#.thing:has-text(ad)\n"
                      "##.bad{color:red}\n"
                      "##   \n"))))
             (content (adblock-content-rules compiled)))
        (assert-equal #:expect '(".ad-banner" "div[data-ad]")
          #:got (adblock-hide-selectors compiled)
          #:name "generic selectors are kept once and sorted")
        (assert-equal #:expect '((cosmetic-scoped . 2) (cosmetic-exception . 1)
                                 (cosmetic-extended . 1) (scriptlet . 1)
                                 (invalid . 2))
          #:got (adblock-skipped compiled)
          #:name "site-scoped, exception, extended, scriptlet and malformed rules are counted")
        (assert-equal #:expect 1
          #:got (length content)
          #:name "the selectors compile into one content rule")
        (assert-equal #:expect "css"
          #:got (assoc-ref (car content) "kind")
          #:name "a stylesheet")
        (assert-equal #:expect
          (string-append
           ".ad-banner { display: none !important; }\n"
           "div[data-ad] { display: none !important; }\n")
          #:got (assoc-ref (car content) "text")
          #:name "one display-none rule per selector")
        (assert-equal #:expect '()
          #:got (adblock-intercept-rules compiled)
          #:name "a cosmetic-only list compiles no network rule")))

    (test "the allow keyword is normalized and wins like a list exception"
      (let ((compiled
             (adblock-compile
              (list (string-append
                     "||ads.example.com^\n"
                     "||example.com^\n"
                     "||sub.example.com^\n"
                     "||unrelated.example.net^\n"))
              #:allow '("EXAMPLE.COM" "bad host"))))
        (assert-equal #:expect '("example.com")
          #:got (adblock-allow-hosts compiled)
          #:name "the allowed host is lower-cased once")
        (assert-equal #:expect '("unrelated.example.net")
          #:got (adblock-block-hosts compiled)
          #:name "every block that overlaps the allowed host is removed")
        (assert-equal #:expect '((invalid . 1))
          #:got (adblock-skipped compiled)
          #:name "an allow entry that is not a host is counted")))

    (test "compiled rules have the policy bundle's shape and encode as JSON"
      (let* ((compiled (adblock-compile
                        (list (string-append "||ads.example.com^\n##.ad\n"))))
             (intercept (adblock-intercept-rules compiled))
             (content (adblock-content-rules compiled))
             (json (scm->json-string
                    (list (cons "intercept" (list->vector intercept))
                          (cons "content" (list->vector content))))))
        (assert-equal #:expect
          '((("action" . "block") ("pattern" . "ads.example.com")))
          #:got intercept
          #:name "an intercept rule is an action/pattern alist")
        (assert-equal #:expect
          '((("kind" . "css")
             ("text" . ".ad { display: none !important; }\n")))
          #:got content
          #:name "a content rule is a kind/text alist")
        (assert-true
          (and (string-contains json "\"pattern\":\"ads.example.com\"")
            (string-contains json "\"kind\":\"css\"")
            #t)
          #:name "both rules survive the JSON encoder the bundle uses")))

    (test "the accessors refuse a value that is not a compilation"
      (assert-equal #:expect #f
        #:got (adblock-compilation? '())
        #:name "a plain list is not a compilation")
      (assert-equal #:expect #t
        #:got (adblock-compilation? (adblock-compile '()))
        #:name "the compiler's answer is one"))))

(define (spec)
  (veritas-run adblock-suite))
