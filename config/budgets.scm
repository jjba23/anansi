;; anansi -- the budget baseline the M7 gate compares against.
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; `scripts/budget-gate.scm' reads this file and the artifact `maak bench'
;; writes (`reports/bench/walking-skeleton.json'), compares every scenario
;; *separately*, and fails when one is more than 10% over its number here.
;;
;; *What a number is.*  A ceiling in milliseconds for one scenario's p95, not
;; the machine's current measurement: a budget is what a change may not exceed,
;; and a regression of more than 10% over it needs a pull request that edits this
;; file, which is the "re-approve" docs/quality.org Section 7.5 asks for.  The
;; measurements this baseline was set beside are recorded in that section.
;;
;; *The paths stay separate.*  `startup.*', `ipc_round_trip' and
;; `prompt_rank*' are the input and command side; `present.native',
;; `present.texture' and `present.frame' are Section 3.3's three frame backends,
;; each its own number, so a paint regression cannot hide behind a fast command or
;; the reverse.  `present.frame' is the serialised-screen backend: the row exists
;; because that backend presents and is measured now, and it measures the seam's
;; presentation record, not a CDP screencast (M6-04's remaining body).
;;
;; *A floor where the measurement is noise.*  The present seam measures tens of
;; nanoseconds on the scripted engine; a budget of 1 ms there is a ceiling for
;; the seam, not a claim that a frame costs a millisecond.  The renderer's frame
;; budget belongs to the engine tasks and is named in the artifact's gaps.
;;
;; `tolerance' is the fraction the gate allows over a number; 0.10 is
;; README.org Section 7.5's ">10% regression fails".

((tolerance . 0.10)
 (recorded-on . "2026-12-14, Void Linux, x86_64, rustc 1.99, Guile 3.0.11")
 (method . "maak bench; nearest-rank p95; numbers in docs/quality.org Section 7.5")
 (scenarios
  ;; Startup: the launcher's two observation lines, in milliseconds.
  ("startup.host_listening_ms" . 120.0)
  ("startup.launcher_to_core_ms" . 150.0)
  ;; The input/command side: one socket round trip at p95.
  ("ipc_round_trip.p95_ms" . 1.0)
  ;; Prompt ranking, at 100k rows and through the wire-bound handler.
  ("prompt_rank.p95_ms" . 16.0)
  ("prompt_rank_handler.p95_ms" . 16.0)
  ;; The chrome seam: a state with ten tabs and a ten-row prompt built, compared
  ;; with the last one and rendered through the headless chrome.  Not GTK's paint.
  ("chrome_render.p95_ms" . 1.0)
  ;; The three frame seams, each separately.  A ceiling for the seam, not a frame.
  ("present.native.p95_ms" . 1.0)
  ("present.texture.p95_ms" . 1.0)
  ("present.frame.p95_ms" . 1.0)))
