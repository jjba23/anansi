;;; navigisto -- the channels the browser is built from
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>
;;;
;;; The channels a checkout pins, so that `maak test' and `maak lint' mean
;;; the same thing on a computer whose Guix was pulled from `master' and on
;;; one that has never pulled anything.  The browser itself needs nothing
;;; outside Guix: the JSON it speaks is its own reader, the sockets it needs
;;; are the Rust host's, and the formatter arrives from the collection.
;;;
;;; A channel pins a commit rather than a branch, and the introduction is
;;; the first signed commit of that commit's history.

(list (channel
       (name 'guix)
       (url "https://codeberg.org/guix/guix.git")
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
       (commit "fa409e368aede631b84259496f4d2b1cd0c1c4c0")
       (introduction
        (make-channel-introduction
         "b0ac3f05075d7959860fc9e1db5871acddea3986"
         (openpgp-fingerprint
          "83BC 6E1C 8726 B8C2 97F8  D16E 24F4 6738 CE11 4AF6")))))
