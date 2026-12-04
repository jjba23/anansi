;; navigisto
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The channel pin every task in maak.scm runs against.
;;
;; A checkout is a source tree plus a guarantee about what reads it.  The
;; guarantee is this file: Guix at a fixed commit, and the jointhefreeworld
;; channel that carries the three programs this project's gate itself uses --
;; `maak' (the task runner), `sift' (the Scheme formatter and linter) and
;; `guile-veritas' (the test framework).  None of the three is in (gnu), so a
;; manifest that named them without this pin would resolve to whatever a machine
;; happened to have installed, and two runs of `maak ci' would be two different
;; gates.
;;
;;   guix time-machine --channels=channels.scm -- shell -m manifest.scm
;;
;; The pin is the one the sibling projects under ~/Hacking carry, so that
;; navigisto, lenkesamler and araneola are built and tested by the same Guix.

(list (channel
        (name 'guix)
        (url "https://git.guix.gnu.org/guix.git")
        (branch "master")
        (commit "ecbebf72c5f59f96aed8d18cfdd0097d7230a1e2")
        (introduction
         (make-channel-introduction "9edb3f66fd807b096b48283debdcddccfea34bad"
          (openpgp-fingerprint
           "BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA"))))
       (channel
        (name 'jointhefreeworld)
        (url "https://github.com/jjba23/guix-jointhefreeworld")
        (branch "trunk")
        (commit "bd5facf3bc6fbc3726ce3df6f599749236ae3f87")
        (introduction
         (make-channel-introduction
          "b0ac3f05075d7959860fc9e1db5871acddea3986"
          (openpgp-fingerprint
           "83BC 6E1C 8726 B8C2 97F8  D16E 24F4 6738 CE11 4AF6")))))
