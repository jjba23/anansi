;; anansi -- the budget baseline the M7 gate compares against.
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; `scripts/budget-gate.scm' reads this file and the artifact `maak bench'
;; writes (`reports/bench/walking-skeleton.json'), compares every scenario
;; *separately*, and fails when one is more than 10% over its number here.
;; `maak bench-webkit' (M9-09) writes the second artifact,
;; `reports/bench/webkit.json', and the gate compares its rows against
;; `webkit-scenarios' when it is run with `--webkit'.  `maak bench-webkit-native'
;; (#48) writes the third artifact, `reports/bench/webkit-native.json', compared
;; against `webkit-native-scenarios' when the gate is run with `--webkit-native'.
;;
;; *What a number is.*  A ceiling in milliseconds for one scenario's p95, not
;; the machine's current measurement: a budget is what a change may not exceed,
;; and a regression of more than 10% over it needs a pull request that edits this
;; file, which is the "re-approve" docs/quality.md the gates ask for.  The
;; measurements this baseline was set beside are recorded in that section.
;;
;; *The paths stay separate.*  `startup.*', `ipc_round_trip' and
;; `prompt_rank' are the input and command side; `present.native',
;; `present.texture' and `present.frame' are the display backends' three frame backends,
;; each its own number, so a paint regression cannot hide behind a fast command or
;; the reverse.  `present.frame' is the serialised-screen backend: the row exists
;; because that backend presents and is measured now, and it measures the seam's
;; presentation record, not a CDP screencast (M6-04's remaining body).
;;
;; *The WebKit rows are the real adapter's, not the scripted double's.*  They are
;; written by `maak bench-webkit' against WebKitGTK 6.0 with the off-screen GTK
;; view (ADR-064, ADR-072) and named after the path they measure:
;; `webkit.first-frame' (attach + navigate + load + first snapshot),
;; `webkit.snapshot' (a dirty frame to its delivered snapshot), `webkit.input-to-frame'
;; (typed text or a click delivered on the host frame clock to the next
;; `take_frame'), `webkit.attach' and `webkit.destroy' (one view's setup and
;; teardown).  The memory soak and the attach/destroy churn soak (M9-10) in the
;; same artifact are judged by the M7-02 15% threshold rather than a millisecond
;; ceiling, so neither has a row here.
;;
;; *The windowed native rows are a second suite (#48, ADR-080).*  They are written
;; by `maak bench-webkit-native' against the real `anansi-window --engine webkit'
;; at 1280x720 and scale 1.0: `webkit-native.first-frame' (attach + navigate + the
;; first painted pixel), `webkit-native.input-to-paint' (typed text through the
;; engine-control wire to the page's repaint) and `webkit-native.call-round-trip'
;; (one `evaluate' across the wire and back).  They stay in their own list, read
;; with `--webkit-native', because they measure a different shape with a different
;; artifact (`reports/bench/webkit-native.json') and a different budget.
;;
;; *A floor where the measurement is noise.*  The present seam measures tens of
;; nanoseconds on the scripted engine; a budget of 1 ms there is a ceiling for
;; the seam, not a claim that a frame costs a millisecond.  The renderer's frame
;; budget belongs to the engine tasks and is named in the artifact's gaps.
;;
;; `tolerance' is the fraction the gate allows over a number; 0.10 is
;; README.md the gates' ">10% regression fails".

((tolerance . 0.10)
 (recorded-on . "2026-12-15, Void Linux, x86_64, rustc 1.99, Guile 3.0.11, WebKitGTK 2.50.3")
 (method . "maak bench or bench-webkit; nearest-rank p95; docs/quality.md 7.5")
 (scenarios
  ;; Startup: the launcher's two observation lines, in milliseconds.
  ("startup.host_listening_ms" . 120.0)
  ("startup.launcher_to_core_ms" . 150.0)
  ;; The input/command side: one socket round trip at p95.
  ("ipc_round_trip.p95_ms" . 1.0)
  ;; The host's internal prompt scorer, at 100k rows (ADR-098: the wire method is
  ;; retired and the core ranks with orderless).
  ("prompt_rank.p95_ms" . 16.0)
  ;; The chrome seam: a state with ten tabs and a ten-row prompt built, compared
  ;; with the last one and rendered through the headless chrome.  Not GTK's paint.
  ("chrome_render.p95_ms" . 1.0)
  ;; The three frame seams, each separately.  A ceiling for the seam, not a frame.
  ("present.native.p95_ms" . 1.0)
  ("present.texture.p95_ms" . 1.0)
  ("present.frame.p95_ms" . 1.0))
 ;; The WebKit budget artifact (M9-09): the real WebKitGTK adapter at 1280x720,
 ;; scale 1.0, measured on the host frame clock.  See docs/quality.md the gates.
 (webkit-scenarios
  ;; A fresh view: attach + navigate + load + the first resampled snapshot.
  ("webkit.first-frame.p95_ms" . 1000.0)
  ;; One dirty frame to the snapshot that answers it, on a loaded view.
  ("webkit.snapshot.p95_ms" . 160.0)
  ;; Typed text or a click delivered on the 16 ms frame clock to the next frame.
  ("webkit.input-to-frame.p95_ms" . 220.0)
  ;; One view's setup and teardown: a GTK window, a WebView and a network session.
  ("webkit.attach.p95_ms" . 80.0)
  ("webkit.destroy.p95_ms" . 40.0))
 ;; The windowed native WebKit suite (#48, ADR-080): the real window at 1280x720,
 ;; scale 1.0, measured through the engine-control wire.  See docs/quality.md
 ;; The gates.
 (webkit-native-scenarios
  ;; A fresh view: attach + navigate + the first painted pixel in the pane.
  ("webkit-native.first-frame.p95_ms" . 1000.0)
  ;; Typed text through the wire to the page's repaint.
  ("webkit-native.input-to-paint.p95_ms" . 160.0)
  ;; One `evaluate` across the wire and back, including the window's 4 ms poll.
  ("webkit-native.call-round-trip.p95_ms" . 40.0)))
