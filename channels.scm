;;; navigisto -- the channel the browser is built from
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The channel a checkout pins, so that `maak test' means the same thing
;;; on a computer whose Guix was pulled from `master' and on one that has
;;; never pulled anything.  The browser itself needs nothing outside Guix:
;;; the JSON it speaks is its own reader, and the sockets it needs are the
;;; Rust host's.

(list (channel
       (name 'navigisto)
       (url "https://github.com/jjba23/navigisto")
       (branch "trunk")
       (commit "87703f06b27aa396757b40141a72f985d30f366b"))
      ;; The toolchain the chores are written in: sift, the formatter
      ;; and linter, arrives from this channel rather than from PATH,
      ;; so a `maak fmt' and a pipeline's check are the same release.
      (channel
       (name 'jointhefreeworld)
       (url "https://github.com/jjba23/guix-jointhefreeworld")
       (branch "trunk")
       (commit "bd5facf3bc6fbc3726ce3df6f599749236ae3f87")
       (introduction
        (make-channel-introduction
         "47e80dedb503273e89bef4962592958df9e428c0"
         (openpgp-fingerprint
          "BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA")))))
