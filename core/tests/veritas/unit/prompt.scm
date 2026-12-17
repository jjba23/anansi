;; anansi -- the prompt buffer, spec for `(anansi prompt)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The properties M2-01 is done when it proves: a source's rows are filtered by
;; what the user typed, the top few are shown, selection and marks name the rows
;; they say, actions run only what was chosen, and a slow source updates the
;; prompt later without blocking the keystroke that started it.  The completion
;; stack adds three claims of its own here: words match in any order (orderless),
;; the total is counted before the limit (the vertical list's count), and an
;; annotation is searched and carried on the wire (marginalia).
;;
;; The asynchronous case uses a real second thread, not a stub: the source
;; returns #f, its thread sleeps and then calls the delivery procedure, and the
;; test calls `prompt-tick!' after the sleep.  A stale delivery comes from the
;; previous generation and must not replace the current query's rows.

(define-module (veritas unit prompt)
  #:use-module (veritas veritas)
  #:use-module (anansi prompt)
  #:use-module (ice-9 threads)
  #:use-module (json)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; The sentence of the `prompt-error' THUNK raised, or #f when it raised none.
(define (refusal-message thunk)
  (catch 'prompt-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; A row with the fields these properties usually need.  The id is required;
;; everything else has the prompt's own defaults.
(define* (row id title #:key (detail "") (annotation "")
              (action #f) (preview #f))
  (make-prompt-row #:id id #:title title #:detail detail
                   #:annotation annotation
                   #:action action #:preview preview))

;; A synchronous source that offers ROWS for every query.
(define (source rows)
  (lambda (query deliver) rows))

;; The ids of ROWS, which is what an assertion usually compares.
(define (row-ids rows)
  (map prompt-row-id rows))

(define prompt-suite
  (suite "a prompt filters, selects and acts on rows from its sources"
    (test "a source's rows are filtered case-insensitively and limited in source order"
      (let* ((prompt (make-prompt #:title "Open" #:limit 3))
             (first (source (list (row "a" "Alpha" #:detail "first source")
                                  (row "b" "Beta" #:detail "second source"))))
             (second (source (list (row "c" "Gamma" #:detail "third source")
                                   (row "d" "Delta" #:detail "fourth source")))))
        (prompt-add-source! prompt 'first first)
        (prompt-add-source! prompt 'second second)
        (prompt-refresh! prompt)
        (assert-equal #:expect '("a" "b" "c")
          #:got (row-ids (prompt-rows prompt))
          #:name "the top-N is source order after the filter")
        (assert-equal #:expect "a"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "the first visible row is selected")
        (prompt-set-input! prompt "BETA")
        (assert-equal #:expect '("b")
          #:got (row-ids (prompt-rows prompt))
          #:name "a case-insensitive title match is the one row offered")
        (assert-equal #:expect "BETA"
          #:got (prompt-input prompt)
          #:name "the prompt keeps the query exactly as typed")
        (prompt-set-input! prompt "third")
        (assert-equal #:expect '("c")
          #:got (row-ids (prompt-rows prompt))
          #:name "the detail is searched too")
        (prompt-set-input! prompt "")
        (assert-equal #:expect '("a" "b" "c")
          #:got (row-ids (prompt-rows prompt))
          #:name "clearing the query restores the limited source order")
        (assert-equal #:expect 3
          #:got (prompt-limit prompt)
          #:name "the limit is the prompt's, not the source's")))

    (test "selection wraps, and a preview follows the selected row"
      (let* ((prompt (make-prompt #:title "Pick" #:limit 10))
             (rows-source (source (list (row "a" "Alpha" #:preview "first preview")
                                        (row "b" "Beta"
                                             #:preview (lambda (row)
                                                         (string-upcase
                                                          (prompt-row-title row))))
                                        (row "c" "Gamma")))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (assert-equal #:expect "first preview"
          #:got (prompt-preview prompt)
          #:name "the selected row's string preview is shown")
        (prompt-next! prompt)
        (assert-equal #:expect "b"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "next selects the second row")
        (assert-equal #:expect "BETA"
          #:got (prompt-preview prompt)
          #:name "a preview procedure is called with the selected row")
        (prompt-next! prompt)
        (prompt-next! prompt)
        (assert-equal #:expect "a"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "next wraps from the last row to the first")
        (prompt-previous! prompt)
        (assert-equal #:expect "c"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "previous wraps from the first row to the last")
        (prompt-select! prompt 1)
        (assert-equal #:expect "b"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "select! names a visible index")
        (assert-matches #:pattern (make-regexp "visible row")
          #:got (refusal-message (lambda () (prompt-select! prompt 3)))
          #:name "an index past the visible rows is refused by name")))

    (test "a window scrolls instead of hiding the rows past its edge"
      (let* ((prompt (make-prompt #:title "Scroll" #:limit 3))
             (rows-source (source (list (row "a" "Alpha")
                                        (row "b" "Beta")
                                        (row "c" "Gamma")
                                        (row "d" "Delta")
                                        (row "e" "Epsilon")))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (assert-equal #:expect '("a" "b" "c")
          #:got (row-ids (prompt-rows prompt))
          #:name "the window starts at the first match")
        (prompt-next! prompt)
        (prompt-next! prompt)
        (assert-equal #:expect '("a" "b" "c")
          #:got (row-ids (prompt-rows prompt))
          #:name "moving inside the window does not scroll it")
        (prompt-next! prompt)
        (assert-equal #:expect '("b" "c" "d")
          #:got (row-ids (prompt-rows prompt))
          #:name "the window follows the selection past its last row")
        (assert-equal #:expect 2
          #:got (prompt-selected-index prompt)
          #:name "the selected row is still the window's last one")
        (assert-equal #:expect 1
          #:got (assoc-ref (prompt-event prompt) "offset")
          #:name "the event says where the window starts in the match list")
        (prompt-next! prompt)
        (assert-equal #:expect '("c" "d" "e")
          #:got (row-ids (prompt-rows prompt))
          #:name "the last match is reachable and the window stops there")
        (assert-equal #:expect 5
          #:got (prompt-total prompt)
          #:name "the total is still every match, not the window")
        (prompt-next! prompt)
        (assert-equal #:expect '("a" "b" "c")
          #:got (row-ids (prompt-rows prompt))
          #:name "wrapping to the first match scrolls back to the start")
        (assert-equal #:expect 0
          #:got (prompt-selected-index prompt)
          #:name "the selection is the window's first row")
        (prompt-previous! prompt)
        (assert-equal #:expect '("c" "d" "e")
          #:got (row-ids (prompt-rows prompt))
          #:name "wrapping back reaches the last match")
        (assert-equal #:expect "Epsilon"
          #:got (prompt-row-title (prompt-selected-row prompt))
          #:name "and the selected row is the row that wrapped")
        (prompt-select! prompt 0)
        (assert-equal #:expect "c"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "select! names a row in the window")))

    (test "marks run every marked row's action in mark order"
      (let* ((prompt (make-prompt #:title "Act" #:limit 10))
             (rows-source (source (list (row "a" "Alpha"
                                             #:action (lambda (row)
                                                        (string-append "ran "
                                                                       (prompt-row-id row))))
                                        (row "b" "Beta"
                                             #:action (lambda (row)
                                                        (string-append "ran "
                                                                       (prompt-row-id row))))
                                        (row "c" "Gamma"
                                             #:action (lambda (row)
                                                        (prompt-row-title row)))))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (prompt-toggle-mark! prompt)
        (prompt-select! prompt 2)
        (prompt-toggle-mark! prompt)
        (assert-equal #:expect '("a" "c")
          #:got (prompt-marks prompt)
          #:name "marks are row ids in the order they were made")
        (assert-true (prompt-marked? prompt (prompt-selected-row prompt))
          #:name "the selected row is marked")
        (assert-equal #:expect '("ran a" "Gamma")
          #:got (prompt-run! prompt)
          #:name "the marked actions run in mark order and return their results")
        (prompt-select! prompt 0)
        (prompt-toggle-mark! prompt)
        (assert-equal #:expect '("c")
          #:got (prompt-marks prompt)
          #:name "toggling a marked row removes its mark")
        (assert-equal #:expect '("Gamma")
          #:got (prompt-run! prompt)
          #:name "the remaining mark still runs")
        (prompt-close! prompt)
        (assert-equal #:expect #f
          #:got (prompt-open? prompt)
          #:name "close! closes the prompt")))

    (test "page, first and last moves clamp instead of wrapping"
      (let* ((prompt (make-prompt #:title "Paged" #:limit 2))
             (rows-source (source (list (row "a" "Alpha")
                                        (row "b" "Beta")
                                        (row "c" "Gamma")
                                        (row "d" "Delta")
                                        (row "e" "Epsilon")))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (assert-equal #:expect 0
          #:got (prompt-selected-index prompt)
          #:name "the prompt starts on its first row")
        (prompt-next-page! prompt)
        (assert-equal #:expect "c"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "a page down moves one window's worth of rows and selects that row")
        (prompt-next-page! prompt)
        (assert-equal #:expect "e"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "another page reaches the last row")
        (prompt-next-page! prompt)
        (assert-equal #:expect "e"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "a page down at the end stays on the last row")
        (prompt-previous-page! prompt)
        (assert-equal #:expect "c"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "a page up moves back one window's worth")
        (prompt-previous-page! prompt)
        (prompt-previous-page! prompt)
        (assert-equal #:expect "a"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "a page up at the start stays on the first row")
        (prompt-last! prompt)
        (assert-equal #:expect "e"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "last selects the final match")
        (prompt-first! prompt)
        (assert-equal #:expect "a"
          #:got (prompt-row-id (prompt-selected-row prompt))
          #:name "first selects the opening match"))
      (let ((empty (make-prompt #:title "Empty" #:limit 3)))
        (assert-equal #:expect empty
          #:got (prompt-first! empty)
          #:name "first on an empty prompt is a no-op")
        (assert-equal #:expect 0
          #:got (prompt-selected-index empty)
          #:name "and its selection stays at zero")
        (assert-equal #:expect empty
          #:got (prompt-last! empty)
          #:name "last on an empty prompt is a no-op")))

    (test "a pointer's row run selects the clicked row and ignores marks"
      (let* ((prompt (make-prompt #:title "Click" #:limit 10))
             (rows-source (source (list (row "a" "Alpha"
                                             #:action (lambda (row)
                                                        (string-append "ran "
                                                                       (prompt-row-id row))))
                                        (row "b" "Beta"
                                             #:action (lambda (row)
                                                        (string-append "ran "
                                                                       (prompt-row-id row))))
                                        (row "c" "Gamma"
                                             #:action (lambda (row)
                                                        (prompt-row-title row)))))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (prompt-toggle-mark! prompt)
        (assert-equal #:expect '("a")
          #:got (prompt-marks prompt)
          #:name "a marked row is not what a click names")
        (assert-equal #:expect '("Gamma")
          #:got (prompt-run-id! prompt "c")
          #:name "the clicked row runs even though another row is marked")
        (assert-equal #:expect 2
          #:got (prompt-selected-index prompt)
          #:name "the clicked row becomes the selection")
        (assert-equal #:expect '("a")
          #:got (prompt-marks prompt)
          #:name "the mark is left as the person made it")
        (assert-equal #:expect "the prompt no longer offers the row \"gone\""
          #:got (refusal-message (lambda () (prompt-run-id! prompt "gone")))
          #:name "an id the prompt no longer has refuses by name")
        (prompt-set-input! prompt "beta")
        (assert-equal #:expect '("ran b")
          #:got (prompt-run-id! prompt "b")
          #:name "an id still names its row after a refresh moves it")))

    (test "orderless words match in any order and the title outranks the detail"
      (let* ((prompt (make-prompt #:title "Orderless" #:limit 10))
             (rows-source
              (source (list (row "a" "Alpha Beta")
                            (row "b" "Gamma" #:detail "alpha beta")
                            (row "c" "Beta" #:detail "alpha")))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (prompt-set-input! prompt "alpha beta")
        (assert-equal #:expect '("a" "c" "b")
          #:got (row-ids (prompt-rows prompt))
          #:name "both words must match, and a title match comes first")
        (assert-equal #:expect 3
          #:got (prompt-total prompt)
          #:name "the total is every match, not only the visible rows")
        (prompt-set-input! prompt "alpha missing")
        (assert-equal #:expect '()
          #:got (row-ids (prompt-rows prompt))
          #:name "a word that matches nothing empties the list")
        (assert-equal #:expect 0
          #:got (prompt-total prompt)
          #:name "and the total is zero")))

    (test "the total is counted before the limit, and ties keep source order"
      (let* ((prompt (make-prompt #:title "Count" #:limit 2))
             (rows-source (source (list (row "a" "Match" #:detail "one")
                                        (row "b" "Match" #:detail "two")
                                        (row "c" "Match" #:detail "three")))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (assert-equal #:expect '("a" "b")
          #:got (row-ids (prompt-rows prompt))
          #:name "the limit keeps the first rows of the source's order")
        (assert-equal #:expect 3
          #:got (prompt-total prompt)
          #:name "the total counts the row the limit hid")
        (prompt-set-input! prompt "match")
        (assert-equal #:expect '("a" "b")
          #:got (row-ids (prompt-rows prompt))
          #:name "an equal score keeps the source's order")
        (assert-equal #:expect 3
          #:got (prompt-total prompt)
          #:name "and the total still counts every tie")))

    (test "a ten-thousand-row source counts every row and keeps the limit"
      (let* ((prompt (make-prompt #:title "Many" #:limit 20))
             (rows
              (let loop ((index 0) (rows '()))
                (if (= index 10000)
                  (reverse rows)
                  (loop (+ index 1)
                        (cons (row (format #f "row-~a" index)
                                   (format #f "Title ~a" index)
                                   #:detail "a row")
                              rows))))))
        (prompt-add-source! prompt 'many (source rows))
        (prompt-refresh! prompt)
        (assert-equal #:expect 10000
          #:got (prompt-total prompt)
          #:name "the total is the whole source, not the visible page")
        (assert-equal #:expect 20
          #:got (length (prompt-rows prompt))
          #:name "the limit still decides how many rows a window draws")))

    (test "an annotation is searched, ranked below the title, and carried on the wire"
      (let* ((prompt (make-prompt #:title "Annotated" #:limit 10))
             (rows-source
              (source (list (row "a" "Something" #:detail "a place"
                                 #:annotation "codeberg.org")
                            (row "b" "Codeberg" #:detail "a forge")))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (prompt-set-input! prompt "codeberg")
        (assert-equal #:expect '("b" "a")
          #:got (row-ids (prompt-rows prompt))
          #:name "a title match comes before an annotation match")
        (let ((event (prompt-event prompt))
              (rows (prompt-event prompt)))
          (assert-equal #:expect 2
            #:got (assoc-ref event "total")
            #:name "the event carries the total")
          (let ((wire-rows (assoc-ref rows "rows")))
            (assert-equal #:expect "codeberg.org"
              #:got (assoc-ref (vector-ref wire-rows 1) "annotation")
              #:name "the event carries each row's annotation")))))

    (test "a negated term removes a row from the list"
      (let* ((prompt (make-prompt #:title "Negated" #:limit 10))
             (rows-source
              (source (list (row "a" "Codeberg" #:detail "a forge")
                            (row "b" "Codeberg" #:detail "documentation")))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (prompt-set-input! prompt "codeberg !forge")
        (assert-equal #:expect '("b")
          #:got (row-ids (prompt-rows prompt))
          #:name "! excludes the row that holds the word")))

    (test "a slow source delivers later without blocking refresh"
      (let* ((prompt (make-prompt #:title "Slow" #:limit 10))
             (async (lambda (query deliver)
                      (call-with-new-thread
                       (lambda ()
                         (usleep 300000)
                         (deliver (list (row "late" "Late result")))))
                      #f)))
        (prompt-add-source! prompt 'slow async)
        (let* ((start (get-internal-real-time))
               (_ (prompt-refresh! prompt))
               (elapsed (/ (- (get-internal-real-time) start)
                           internal-time-units-per-second)))
          (assert-true (< elapsed 0.1)
            #:name "refresh returned before the source's thread woke")
          (assert-equal #:expect '()
            #:got (prompt-rows prompt)
            #:name "an asynchronous source shows nothing until it delivers")
          ;; Poll instead of sleeping once: a loaded worker can schedule the
          ;; delivery thread after a fixed sleep and make this spec flaky.
          (assert-true
            (let wait ((tries 0))
              (cond
                [(prompt-tick! prompt) #t]
                [(>= tries 100) #f]
                [else (usleep 10000) (wait (+ tries 1))]))
            #:name "tick applied the delivery that arrived")
          (assert-equal #:expect '("late")
            #:got (row-ids (prompt-rows prompt))
            #:name "the delivered row is now visible")
          (assert-equal #:expect #f
            #:got (prompt-tick! prompt)
            #:name "a tick with no delivery answers #f"))))

    (test "a delivery from an older query cannot replace the current rows"
      (let* ((prompt (make-prompt #:title "Stale" #:limit 10))
             (deliveries (make-vector 4 #f))
             (async (lambda (query deliver)
                      (vector-set! deliveries
                                   (if (string=? query "old") 0 1)
                                   deliver)
                      #f)))
        (prompt-add-source! prompt 'async async)
        (prompt-refresh! prompt)
        (prompt-set-input! prompt "old")
        (let ((old-deliver (vector-ref deliveries 0)))
          (prompt-set-input! prompt "new")
          (old-deliver (list (row "old-row" "Old result")))
          (assert-equal #:expect #f
            #:got (prompt-tick! prompt)
            #:name "the stale generation is ignored")
          (assert-equal #:expect '()
            #:got (prompt-rows prompt)
            #:name "and no old row replaces the new query")
          ((vector-ref deliveries 1) (list (row "new-row" "New result")))
          (assert-true (prompt-tick! prompt)
            #:name "the current delivery still applies")
          (assert-equal #:expect '("new-row")
            #:got (row-ids (prompt-rows prompt))
            #:name "the current query's row is visible"))))

    (test "a marked row that disappears refuses instead of running the selection"
      (let* ((prompt (make-prompt #:title "Marked" #:limit 10))
             (ran '())
             (rows-source (lambda (query deliver)
                            (if (string=? query "Beta")
                              (list (row "b" "Beta"
                                         #:action (lambda (row)
                                                    (set! ran (cons "b" ran)) "b")))
                              (list (row "a" "Alpha"
                                         #:action (lambda (row)
                                                    (set! ran (cons "a" ran)) "a"))
                                    (row "b" "Beta"
                                         #:action (lambda (row)
                                                    (set! ran (cons "b" ran)) "b")))))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (prompt-toggle-mark! prompt)
        (prompt-set-input! prompt "Beta")
        (assert-equal #:expect '("a")
          #:got (prompt-marks prompt)
          #:name "the mark stays on the row the user marked")
        (assert-equal #:expect '("b")
          #:got (row-ids (prompt-rows prompt))
          #:name "the filtered prompt shows only the unmarked row")
        (assert-matches #:pattern (make-regexp "no longer offered")
          #:got (refusal-message (lambda () (prompt-run! prompt)))
          #:name "a mark that no longer resolves refuses the run")
        (assert-equal #:expect '()
          #:got ran
          #:name "the selected row's action did not run in the mark's place")))

    (test "asynchronous deliveries apply oldest to newest and a close refuses actions"
      (let* ((prompt (make-prompt #:title "Order" #:limit 10))
             (deliver! #f)
             (async (lambda (query deliver)
                      (set! deliver! deliver)
                      #f)))
        (prompt-add-source! prompt 'async async)
        (prompt-refresh! prompt)
        (deliver! (list (row "first" "First")))
        (deliver! (list (row "second" "Second")))
        (assert-true (prompt-tick! prompt)
          #:name "the tick applied both deliveries")
        (assert-equal #:expect '("second")
          #:got (row-ids (prompt-rows prompt))
          #:name "the newest delivery wins, not the one enqueued last-first")
        (prompt-close! prompt)
        (deliver! (list (row "after-close" "After close")))
        (assert-equal #:expect #f
          #:got (prompt-tick! prompt)
          #:name "a delivery after close is not applied")
        (assert-matches #:pattern (make-regexp "prompt is closed")
          #:got (refusal-message (lambda () (prompt-run! prompt)))
          #:name "a closed prompt does not run an action")))

    (test "a preview procedure must answer a string"
      (let* ((prompt (make-prompt #:title "Preview" #:limit 10))
             (rows-source (source (list (row "x" "Bad preview"
                                             #:preview (lambda (row) 42))))))
        (prompt-add-source! prompt 'rows rows-source)
        (assert-matches #:pattern (make-regexp "preview procedure returned 42")
          #:got (refusal-message (lambda () (prompt-refresh! prompt)))
          #:name "a non-string preview is refused by name, not drawn as a number")
        (assert-equal #:expect '()
          #:got (prompt-rows prompt)
          #:name "a refused preview leaves no rows behind")
        (assert-equal #:expect 0
          #:got (prompt-selected-index prompt)
          #:name "and the selection is the only index an empty prompt can draw")
        (assert-equal #:expect #f
          #:got (prompt-preview prompt)
          #:name "and no old preview survives the refusal")))

    (test "a malformed refresh clears rows, selection and preview together"
      (let* ((prompt (make-prompt #:title "Malformed" #:limit 10))
             (bad? #f)
             (rows-source
              (lambda (query deliver)
                (if bad?
                  42
                  (list (row "a" "Alpha" #:preview "alpha preview")
                        (row "b" "Beta" #:preview "beta preview")
                        (row "c" "Gamma" #:preview "gamma preview"))))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (prompt-select! prompt 2)
        (set! bad? #t)
        (assert-matches #:pattern (make-regexp "list of prompt rows")
          #:got (refusal-message (lambda () (prompt-refresh! prompt)))
          #:name "a source that answers a non-list is refused")
        (assert-equal #:expect '()
          #:got (prompt-rows prompt)
          #:name "the old rows do not survive the malformed answer")
        (assert-equal #:expect 0
          #:got (prompt-selected-index prompt)
          #:name "the selected index is reset before a host can see it")
        (assert-equal #:expect #f
          #:got (prompt-preview prompt)
          #:name "the old preview is cleared with the rows")))

    (test "a throwing preview leaves the previous selection and preview"
      (let* ((prompt (make-prompt #:title "Throwing preview" #:limit 10))
             (rows-source
              (source (list (row "a" "Alpha" #:preview "alpha preview")
                            (row "b" "Beta"
                                 #:preview (lambda (row)
                                             (error "preview broke")))))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (assert-true
          (catch 'misc-error
                 (lambda () (prompt-select! prompt 1) #f)
                 (lambda (key . arguments) #t))
          #:name "a throwing preview reaches the caller")
        (assert-equal #:expect 0
          #:got (prompt-selected-index prompt)
          #:name "the old selection is not committed")
        (assert-equal #:expect "alpha preview"
          #:got (prompt-preview prompt)
          #:name "and the old preview stays beside it")))

    (test "a throwing preview on a delivery leaves a coherent empty prompt"
      (let* ((prompt (make-prompt #:title "Async preview" #:limit 10))
             (deliver! #f)
             (async (lambda (query deliver)
                      (set! deliver! deliver)
                      #f)))
        (prompt-add-source! prompt 'async async)
        (prompt-refresh! prompt)
        (deliver! (list (row "bad" "Bad preview"
                             #:preview (lambda (row) (error "async preview broke")))))
        (assert-true
          (catch 'misc-error
                 (lambda () (prompt-tick! prompt) #f)
                 (lambda (key . arguments) #t))
          #:name "the throwing preview reaches the tick's caller")
        (assert-equal #:expect '()
          #:got (prompt-rows prompt)
          #:name "the delivered rows are not left visible")
        (assert-equal #:expect 0
          #:got (prompt-selected-index prompt)
          #:name "the selection stays at the only index an empty prompt draws")
        (assert-equal #:expect #f
          #:got (prompt-preview prompt)
          #:name "and no preview is left beside it")))

    (test "the prompt event carries every field the host draws"
      (let* ((prompt (make-prompt #:title "Open URL" #:limit 10))
             (rows-source (source (list (make-prompt-row
                                         #:id "bookmark-1"
                                         #:title "Codeberg"
                                         #:detail "forge"
                                         #:attributes '((kind . "bookmark"))
                                         #:action (lambda (row) "opened"))))))
        (prompt-add-source! prompt 'rows rows-source)
        (prompt-refresh! prompt)
        (prompt-toggle-mark! prompt)
        (let* ((event (prompt-event prompt))
               (rows (assoc-ref event "rows"))
               (row (vector-ref rows 0))
               (attributes (assoc-ref row "attributes")))
          (assert-equal #:expect "prompt"
            #:got (assoc-ref event "event")
            #:name "the event names itself")
          (assert-equal #:expect "Open URL"
            #:got (assoc-ref event "title")
            #:name "the event carries the title")
          (assert-equal #:expect "bookmark-1"
            #:got (assoc-ref row "id")
            #:name "the row carries its id")
          (assert-true (assoc-ref row "marked")
            #:name "the row carries the prompt's mark")
          (assert-equal #:expect "bookmark"
            #:got (assoc-ref attributes "kind")
            #:name "an attribute key becomes the wire's string key")
          (assert-equal #:expect "prompt.close"
            #:got (assoc-ref (prompt-close-event) "event")
            #:name "the close event names itself")
          ;; The adapter must survive the transport, not only look right as an
          ;; alist: `(json)' reads a list of alists as one object, so rows have
          ;; to be a vector to become the schema's array.
          (let* ((json (scm->json-string event))
                 (decoded (json->scm (open-input-string json))))
            (assert-true (vector? (assoc-ref decoded "rows"))
              #:name "the adapter's rows serialize as a JSON array")
            (assert-equal #:expect 1
              #:got (vector-length (assoc-ref decoded "rows"))
              #:name "the serialized array has the row")))))

    (test "a menu prompt carries its style and anchor on the wire"
      (let* ((prompt (make-prompt #:title "Context menu" #:limit 10))
             (rows (source (list (row "a" "Back") (row "b" "Reload")))))
        (prompt-add-source! prompt 'rows rows)
        (prompt-refresh! prompt)
        (assert-equal #:expect 'prompt
          #:got (prompt-presentation prompt)
          #:name "a prompt is the bottom prompt by default")
        (let ((event (prompt-event prompt)))
          (assert-equal #:expect #f
            #:got (assoc-ref event "style")
            #:name "an ordinary prompt has no menu style")
          (assert-equal #:expect #f
            #:got (assoc-ref event "anchor")
            #:name "and no menu anchor"))
        (prompt-set-presentation! prompt 'menu (cons 17 29))
        (assert-equal #:expect 'menu
          #:got (prompt-presentation prompt)
          #:name "presentation remembers a menu")
        (assert-equal #:expect (cons 17 29)
          #:got (prompt-anchor prompt)
          #:name "and its frame anchor")
        (let* ((event (prompt-event prompt))
               (anchor (assoc-ref event "anchor")))
          (assert-equal #:expect "menu"
            #:got (assoc-ref event "style")
            #:name "the event names the menu style")
          (assert-equal #:expect 17
            #:got (assoc-ref anchor "x")
            #:name "and the anchor's x")
          (assert-equal #:expect 29
            #:got (assoc-ref anchor "y")
            #:name "and the anchor's y"))
        (assert-matches #:pattern (make-regexp "anchor")
          #:got (refusal-message
                 (lambda ()
                   (prompt-set-presentation!
                    (make-prompt #:title "Bad") 'menu #f)))
          #:name "a menu without an anchor is refused")
        (assert-matches #:pattern (make-regexp "non-negative")
          #:got (refusal-message
                 (lambda ()
                   (prompt-set-presentation!
                    (make-prompt #:title "Bad") 'menu (cons -1 2))))
          #:name "a menu with a negative anchor point is refused")
        (assert-matches #:pattern (make-regexp "no anchor")
          #:got (refusal-message
                 (lambda ()
                   (prompt-set-presentation!
                    (make-prompt #:title "Bad") 'prompt (cons 1 2))))
          #:name "an ordinary prompt refuses an anchor")))

    (test "two sources may not offer the same row id"
      (let* ((prompt (make-prompt #:title "Identity" #:limit 10))
             (first (source (list (row "same" "First"))))
             (second (lambda (query deliver)
                       (if (string=? query "bad")
                         (list (row "same" "Second"))
                         (list (row "other" "Other"))))))
        (prompt-add-source! prompt 'first first)
        (prompt-add-source! prompt 'second second)
        (prompt-refresh! prompt)
        (assert-equal #:expect '("same" "other")
          #:got (row-ids (prompt-rows prompt))
          #:name "the unique snapshot is applied")
        (assert-matches #:pattern (make-regexp "share the id")
          #:got (refusal-message (lambda () (prompt-set-input! prompt "bad")))
          #:name "a duplicate row id is refused before the snapshot is applied")
        (assert-equal #:expect "bad"
          #:got (prompt-input prompt)
          #:name "the failed query is still the one the user typed")
        (assert-equal #:expect '()
          #:got (prompt-rows prompt)
          #:name "a failed refresh leaves no stale rows for the new query")
        (assert-equal #:expect 0
          #:got (prompt-selected-index prompt)
          #:name "and a failed refresh resets the selection")
        (assert-equal #:expect #f
          #:got (prompt-preview prompt)
          #:name "and clears the old preview")))

    (test "a raising source does not take the other sources down"
      (let* ((prompt (make-prompt #:title "Isolated" #:limit 10))
             (bad (lambda (query deliver)
                    (error "this source is broken")))
             (good (source (list (row "kept" "Still here")))))
        (prompt-add-source! prompt 'bad bad)
        (prompt-add-source! prompt 'good good)
        (prompt-refresh! prompt)
        (assert-equal #:expect '("kept")
          #:got (row-ids (prompt-rows prompt))
          #:name "the healthy source still offers its row")))

    (test "empty prompts and rows without actions refuse by name"
      (let ((prompt (make-prompt #:title "Empty")))
        (assert-matches #:pattern (make-regexp "no row")
          #:got (refusal-message (lambda () (prompt-run! prompt)))
          #:name "running an empty prompt is refused")
        (assert-matches #:pattern (make-regexp "no selected row")
          #:got (refusal-message (lambda () (prompt-toggle-mark! prompt)))
          #:name "marking an empty prompt is refused"))
      (let* ((prompt (make-prompt #:title "Inert"))
             (inert (source (list (row "x" "No action")))))
        (prompt-add-source! prompt 'rows inert)
        (prompt-refresh! prompt)
        (assert-matches #:pattern (make-regexp "no action")
          #:got (refusal-message (lambda () (prompt-run! prompt)))
          #:name "a row without an action refuses the run")
        (assert-matches #:pattern (make-regexp "non-empty string")
          #:got (refusal-message
                 (lambda () (make-prompt-row #:id "" #:title "Bad")))
          #:name "a row id must be text"))
      (let ((prompt (make-prompt #:title "Duplicate")))
        (prompt-add-source! prompt 'same (source '()))
        (assert-matches #:pattern (make-regexp "already has a source")
          #:got (refusal-message
                 (lambda () (prompt-add-source! prompt 'same (source '()))))
          #:name "two sources cannot share a name")))))

(define (spec)
  (veritas-run prompt-suite))
