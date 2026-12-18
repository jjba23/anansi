;; anansi -- the pinned siblings, spec for `(siblings pins)' and the wrappers
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M4-01's *done when* has two halves, and this spec is both:
;;
;; - the pin check fails on a mismatched tag or commit, and on a file that has
;;   stopped repeating a pin -- proven here with probes, so the proof needs no
;;   checkout and no network;
;; - the upstream suites we depend on are what `maak ci' runs -- named on the pin
;;   itself, and exercised by `maak siblings-test'.
;;
;; The wrappers are tested at the same time because a pin that nothing imports is
;; a comment.  `(anansi internal araneola)' and `(anansi internal lenkesamler)'
;; each answer from the sibling when it is on the load path and from their
;; documented fallback when it is not; the tests below compare the two answers, so
;; a fallback that drifts is a red build rather than a wrong bookmarks file.

(define-module (veritas unit siblings)
  #:use-module (veritas veritas)
  #:use-module (siblings pins)
  #:use-module ((anansi core) #:select (pinned-sibling-rows))
  #:use-module (anansi internal araneola)
  #:use-module (anansi internal lenkesamler)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

;; One pin, spelled here so a test can make it wrong in exactly one way.
(define* (a-pin #:key (name "sibling") (tag "v1.2.3")
                (commit "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"))
  (list (cons 'name name)
        (cons 'url "https://example.org/sibling")
        (cons 'tag tag)
        (cons 'commit commit)
        (cons 'modules '("sibling module"))))

(define (finding-mentions? findings pattern)
  (and (any (lambda (finding) (string-contains finding pattern)) findings)
    #t))

(define siblings-suite
  (suite "the pinned siblings are data, and a mismatch is a finding"
    (test "the pin file names both siblings, the pinned modules and full commits"
      (let ((pins (sibling-pins)))
        (assert-equal #:expect '("lenkesamler" "araneola")
          #:got (map pin-name pins)
          #:name "the two siblings the sibling rules name are pinned, in order")
        (assert-true (every sibling-pin? pins)
          #:name "every entry is a complete pin")
        (assert-true (every (lambda (pin)
                              (and (= (string-length (pin-commit pin)) 40)
                                (string-prefix? "v" (pin-tag pin))))
                            pins)
          #:name "a commit is forty characters and a tag is a release")
        (assert-true (and (member "lenkesamler renderer scheme"
                                  (pin-modules (sibling-pin "lenkesamler")))
                       #t)
          #:name "the Scheme renderer is a consumed module")
        (assert-true (and (member "araneola url"
                                  (pin-modules (sibling-pin "araneola")))
                       #t)
          #:name "canonical-url's module is a consumed module")))

    (test "a pin file with a duplicate name, a short commit or a bare tag is refused"
      (let ((findings (pin-file-findings
                       (list (a-pin #:name "twice")
                             (a-pin #:name "twice"
                                    #:tag "1.2.3"
                                    #:commit "abc")))))
        (assert-true (finding-mentions? findings "names twice")
          #:name "a duplicate name is a finding")
        (assert-true (finding-mentions? findings "is not a release tag")
          #:name "a tag without its v is a finding")
        (assert-true (finding-mentions? findings "is not a full lower-case commit")
          #:name "a short commit is a finding")))

    (test "a checkout at another commit or tag is two findings, naming both"
      (let* ((pin (a-pin))
             (findings (pin-findings
                        (list pin)
                        #:commit-probe (lambda (name)
                                         "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")
                        #:tag-probe (lambda (name) "v0.0.1"))))
        (assert-equal #:expect 2
          #:got (length findings)
          #:name "a wrong commit and a wrong tag are two things wrong")
        (assert-true (finding-mentions? findings "the pin is v1.2.3")
          #:name "the commit finding names the pinned tag")
        (assert-true (finding-mentions? findings "is at tag v0.0.1")
          #:name "the tag finding names the tag the checkout is on")))

    (test "a checkout at the pin has no finding, and one that is absent is a skip"
      (let* ((pin (a-pin))
             (expected (pin-commit pin))
             (matching (pin-findings (list pin)
                                     #:commit-probe (lambda (name) expected)
                                     #:tag-probe (lambda (name) (pin-tag pin))))
             (absent (pin-findings (list pin)
                                   #:commit-probe (lambda (name) #f)
                                   #:tag-probe (lambda (name) #f))))
        (assert-equal #:expect '()
          #:got matching
          #:name "the pinned commit under the pinned tag is no finding")
        (assert-equal #:expect '()
          #:got absent
          #:name "a checkout that is not there is a named skip, not a finding")))

    (test "a file that stopped repeating a pin, or is missing, is a finding"
      (let ((pins (list (a-pin #:name "one")))
            (texts (lambda (path)
                     (cond
                       [(string=? path "manifest.scm") "v1.2.3"
                        "no pin here"]
                       [(string=? path "guix.scm") "v1.2.3"]
                       [else #f]))))
        (let ((findings (mention-findings pins #:file-text texts)))
          (assert-true (finding-mentions? findings "manifest.scm does not name one's pin")
            #:name "a file without the tag is a finding")
          (assert-true (finding-mentions? findings "flake.nix is missing")
            #:name "a missing file is a finding, not a pass"))))

    (test "canonical-url answers the documented rule, and agrees with the sibling"
      (assert-equal #:expect "http://example.org/a?b=1"
        #:got (canonical-url "HTTP://Example.ORG:80/a?b=1#top")
        #:name "scheme and host are lower-cased, the default port and fragment go")
      (assert-equal #:expect "https://example.org/"
        #:got (canonical-url "https://example.org")
        #:name "an empty path is /")
      (assert-equal #:expect "https://example.org/?q="
        #:got (canonical-url "https://example.org/?q=#x")
        #:name "a query loses only its fragment")
      (assert-equal #:expect #f
        #:got (canonical-url "mailto:someone@example.org")
        #:name "a mailto address has no canonical page identity")
      (assert-equal #:expect #f
        #:got (canonical-url "not a url")
        #:name "a bare sentence is not a URL")
      (when (araneola-available?)
        (for-each
         (lambda (url)
           (assert-equal #:expect (canonical-url url)
             #:got (canonical-url url #:sibling? #f)
             #:name (string-append "the fallback agrees with araneola for " url)))
         '("https://example.org/a/../b?x=1#f"
           "HTTP://EXAMPLE.ORG:80/"
           "https://example.org:443/path"
           "http://example.org:8080/x"
           "https://example.org/?q=a%20b"))))

    (test "same-site? compares hosts, not string prefixes"
      (assert-true (same-site? "https://example.org/a" "http://example.org/b")
        #:name "two schemes on one host are one site")
      (assert-false (same-site? "https://example.org/" "https://example.com.evil.test/")
        #:name "a lookalike host is another site")
      (assert-false (same-site? "mailto:someone@example.org" "mailto:someone@example.org")
        #:name "two addresses with no host are not one site"))

    (test "the bookmarks writer is lenkesamler's file, byte for byte"
      (let* ((bookmarks (list (list 'dir "Work"
                                    (list 'url "codeberg.org/x"
                                          #:name "Codeberg"
                                          #:added "2025-01-22"
                                          #:tags (list 'dev)))
                              (list 'url "example.org")))
             (source (bookmarks-source bookmarks)))
        (assert-true (and (string-prefix? ";;; Lenkesamler bookmarks." source) #t)
          #:name "the file begins with the sibling's own header")
        (assert-true (and (string-contains source "(define-module (lenkesamler bookmarks)") #t)
          #:name "the file is the module lenkesamler reads")
        (assert-true (and (string-contains source "(url \"example.org\")") #t)
          #:name "a link named by its address is one form")
        (assert-true (and (string-contains source "#:tags '(dev)") #t)
          #:name "tags are written as the list they are")
        (when (lenkesamler-available?)
          (assert-equal #:expect source
            #:got (bookmarks-source bookmarks #:sibling? #f)
            #:name "the fallback writer is the same bytes as the sibling's"))))

    (test "a bookmark datum refuses an anansi-only key"
      (assert-true (bookmark-datum? (list 'url "example.org"))
        #:name "a plain link is a bookmark")
      (assert-true (bookmark-datum? (list 'dir "D" (list 'url "x" #:name "X")))
        #:name "a folder of links is a bookmark")
      (assert-false (bookmark-datum? (list 'url "example.org" #:visits 3))
        #:name "a derived field is not the file's (the sibling rules, rule 4)")
      (assert-false (bookmark-datum? (list 'folder "D"))
        #:name "a folder is dir, not folder"))

    (test "a browser export is read into the datum anansi stores"
      (when (lenkesamler-available?)
        (let ((bookmarks
               (bookmarks-of-import-text
                (string-append
                 "<!DOCTYPE NETSCAPE-Bookmark-file-1>"
                 "<DL><P><DT><H3>Work</H3><DL><P>"
                 "<DT><A HREF=\"https://example.org/\" TAGS=\"dev,web\">Example</A>"
                 "</DL><P></DL><P>"))))
          (assert-equal #:expect 1
            #:got (length bookmarks)
            #:name "one folder at the top")
          (assert-true (bookmark-datum? (car bookmarks))
            #:name "the imported folder is the DSL's own shape"))))

    (test "every export mode narrows to the sibling's renderer"
      (when (lenkesamler-available?)
        (for-each
         (lambda (mode)
           (assert-true (string? (render-bookmarks-text
                                  (list (list 'url "example.org"))
                                  mode))
             #:name (string-append "the " (symbol->string mode) " export is a document")))
         '(scheme html xbel org markdown csv json))))))

(define version-suite
  (suite "the version action names the pins it has, and nothing it has not"
    (test "the rows are the pin file's two siblings, in order"
      (assert-equal #:expect '(("lenkesamler" "v0.2.7") ("araneola" "v0.2.20"))
        #:got (pinned-sibling-rows)
        #:name "a checkout's version report carries both pinned tags"))

    (test "a build with no pin file on the load path has no rows, and no crash"
      ;; The packaged case (M8-01): `resolve-module' answers with an empty module
      ;; for a name it cannot find, so a version report that asked it directly
      ;; crashed with `no variable sibling-pins' instead of printing the version.
      (assert-equal #:expect '()
        #:got (pinned-sibling-rows '(no such sibling pin module))
        #:name "a run without the pin file says only what it is")
      (assert-equal #:expect '()
        #:got (pinned-sibling-rows '(ice-9 match))
        #:name "a module that exists but carries no pins is the same case"))))

(define (spec)
  (veritas-run siblings-suite)
  (veritas-run version-suite))
