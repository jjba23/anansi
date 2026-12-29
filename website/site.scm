;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The site: render every page into `website/dist/'.
;;
;; This is the script `maak site' runs, and it is the whole of the render:
;;
;;   website/dist/index.html          the landing page
;;   website/dist/readme.html         README.md
;;   website/dist/docs/*.html         the chapters under docs/
;;   website/dist/docs/adr/*.html     the decision records, and their index
;;   website/dist/resources/          the images, the films and the badges
;;   website/dist/LICENSE             the licence, which the readme links to
;;
;; The stylesheet is not written here: `website/prune.scm' writes it, pruned to
;; the classes these pages carry, out of the framework's own sheet.  Run that
;; after this, or run `maak site', which does both.
;;
;;   guile -L website -L ../hygguile/src website/site.scm
;;
;; A script, not a module: run it, and let its exit status be the answer.

(use-modules (ice-9 format)
             (ice-9 ftw)
             (ice-9 textual-ports)
             (srfi srfi-1)
             (srfi srfi-13)
             (site docs)
             (site page)
             (site landing))

(define dist "website/dist")

;; The tree's own directory that every page's links are written against: the
;; pages mirror the tree, so `resources/badges/maak.svg' in the readme is
;; `website/dist/resources/badges/maak.svg' here.
(define resources "resources")

(define license "LICENSE")

(define (mkdir-p path)
  "Create PATH and every directory above it."
  (unless (or (string-null? path) (file-exists? path))
    (mkdir-p (dirname path))
    (mkdir path)))

(define (write-page path text)
  "Write one page of the site, creating the directory it lands in."
  (let ((target (string-append dist "/" path)))
    (mkdir-p (dirname target))
    (call-with-output-file target
                           (lambda (port) (display text port)))
    (format #t "  ~a (~a bytes)~%" path (string-length text))))

(define (copy-tree from to)
  "Copy every file under FROM into TO."
  (mkdir-p to)
  (map (lambda (name)
         (let ((source (string-append from "/" name))
               (target (string-append to "/" name)))
           (if (eq? 'directory (stat:type (stat source)))
             (copy-tree source target)
             (begin
               (copy-file source target)
               target))))
       (scandir from (lambda (name) (not (member name '("." "..")))))))

;; A tree removed with its files and directories: the site is rebuilt from
;; nothing every run, so a page a change deleted cannot stay behind.
(define (delete-tree path)
  "Remove PATH, a file or a directory and everything under it."
  (if (eq? 'directory (stat:type (stat path)))
    (begin
      (for-each (lambda (name)
                  (delete-tree (string-append path "/" name)))
                (scandir path
                         (lambda (name)
                           (not (member name '("." ".."))))))
      (rmdir path))
    (delete-file path)))

;; ====== The render ======

;; A clean tree every time: a page that a change deleted would otherwise stay
;; behind and be served by the next `python3 -m http.server' or `darkhttpd'.
(when (file-exists? dist)
  (delete-tree dist))

(mkdir-p dist)

(display "anansi site: rendering\n")

(define documents (documents))

(write-page "index.html" (landing-page documents))

(for-each (lambda (document)
            (write-page (document-output document)
                        (document-page document documents)))
          documents)

;; The assets the pages point at, and the licence they link to.  The pages are
;; their own statement of what they need: a link that leaves for `resources/'
;; resolves here or not at all.
(display "anansi site: copying the assets\n")
(copy-tree resources (string-append dist "/resources"))
(copy-file license (string-append dist "/LICENSE"))

(display
 (format #f "anansi site: ~a pages and ~a documents into ~a~%"
         (+ 1 (length documents))
         (length documents)
         dist))
