;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The prompt buffer: rows offered by named sources, filtered by what the user
;; has typed, selected, marked and acted on (README.org, Section 4.2; task
;; M2-01).
;;
;; A prompt is a value the core composes and the chrome draws.  It owns no
;; socket, reads no key and knows no buffer: a command or a mode adds a source,
;; the source answers rows, and the prompt keeps the best few of them.  Matching
;; is orderless (`(anansi orderless)'): every word of the query must match in
;; any order, and the title outranks the detail, which outranks the annotation.
;; A row's annotation is Marginalia's contribution (`(anansi marginalia)'); the
;; total the prompt publishes beside the selected index is the vertical list's
;; count, the part of Vertico's display the core can own.
;;
;; *Why sources are named and the prompt keeps their rows apart.*  A source may
;; answer synchronously or from another thread, and a slow one must not hold up
;; a keystroke.  Keeping one row list per source lets a late delivery replace
;; only its own source, while `prompt-refresh!' starts a new generation and
;; `prompt-tick!' drops any delivery that belongs to a query the user has
;; already typed past.
;;
;; Nothing here does I/O, names an OS, runs on an input or frame path, or reads
;; the clock: a prompt is state, and its owner decides when to tick it.

(define-module (anansi prompt)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 threads)
  #:use-module (anansi orderless)
  #:export (make-prompt
            prompt?
            prompt-title
            prompt-input
            prompt-set-input!
            prompt-limit
            prompt-total
            prompt-selected-index
            prompt-select!
            prompt-next!
            prompt-previous!
            prompt-add-source!
            prompt-refresh!
            prompt-tick!
            prompt-rows
            prompt-selected-row
            prompt-preview
            prompt-toggle-mark!
            prompt-marked?
            prompt-marks
            prompt-run!
            prompt-close!
            prompt-open?
            prompt-event
            prompt-close-event
            make-prompt-row
            prompt-row?
            prompt-row-id
            prompt-row-title
            prompt-row-detail
            prompt-row-attributes
            prompt-row-annotation
            prompt-row-with-annotation
            prompt-row-with-id
            prompt-row-action
            prompt-row-preview))

;; Raise a `prompt-error' naming the refusing procedure and the values the
;; sentence talks about.  The key is the prompt layer's own, as `buffer-error'
;; and `tree-error' are their layers', so a test or a caller does not catch the
;; whole process to see a bad row.
(define (refuse procedure message . arguments)
  (apply scm-error 'prompt-error procedure message arguments (list #f)))

(define (check-row-id procedure value)
  (unless (and (string? value) (> (string-length value) 0))
    (refuse procedure "a prompt row's id is a non-empty string, not ~s" value))
  value)

(define (check-text procedure name value)
  (unless (string? value)
    (refuse procedure "a prompt row's ~a is a string, not ~s" name value))
  value)

(define (check-attributes procedure value)
  (unless (and (list? value)
            (every (lambda (attribute)
                     (and (pair? attribute)
                       (symbol? (car attribute))
                       (string? (cdr attribute))))
                   value))
    (refuse procedure
            "a prompt row's attributes are (symbol . string) pairs, not ~s"
            value))
  value)

;; One row a source offers.  The id is the row's identity across a refresh and
;; across a mark; the title, detail and annotation are what the user reads and
;; what the orderless filter searches.  Attributes are a source's tags (not
;; another title), and the action and preview are optional: a source that only
;; lists places is useful before the command that acts on one exists.
;;
;; The annotation is Marginalia's margin: a short fact the command knows about
;; the row and the title does not say -- a command's key, a visit's site, a
;; download's size.  It is a string and never part of the title, so a renderer
;; can place it apart and the filter can still find it.
(define-record-type <prompt-row>
  (%make-prompt-row id title detail attributes annotation action preview)
  prompt-row?
  (id prompt-row-id)
  (title prompt-row-title)
  (detail prompt-row-detail)
  (attributes prompt-row-attributes)
  (annotation prompt-row-annotation)
  (action prompt-row-action)
  (preview prompt-row-preview))

(define* (make-prompt-row #:key (id "") (title "") (detail "")
                          (attributes '()) (annotation "")
                          (action #f) (preview #f))
  "Return a prompt row with ID, TITLE, DETAIL, ATTRIBUTES, ANNOTATION and PREVIEW.

ID is a non-empty string and is the row's identity; TITLE, DETAIL and
ANNOTATION are text the filter searches; ATTRIBUTES is an alist of symbols to
strings.  ACTION is a procedure of the row run when it is chosen, and PREVIEW is
a string or a procedure of the row that returns one.  Both may be #f, which
means the row is shown but cannot be acted on or previewed."
  (%make-prompt-row (check-row-id 'make-prompt-row id)
                    (check-text 'make-prompt-row "title" title)
                    (check-text 'make-prompt-row "detail" detail)
                    (check-attributes 'make-prompt-row attributes)
                    (check-text 'make-prompt-row "annotation" annotation)
                    (if action
                      (begin
                        (unless (procedure? action)
                          (refuse 'make-prompt-row
                                  "a prompt row's action is a procedure or #f, not ~s"
                                  action))
                        action)
                      #f)
                    (if (or (not preview) (string? preview) (procedure? preview))
                      preview
                      (refuse 'make-prompt-row
                              "a prompt row's preview is a string, a procedure or #f, not ~s"
                              preview))))

(define (prompt-row-with-id row id)
  "Return ROW with ID as its identity, and everything else unchanged.

A caller combining rows from several sources uses this to keep their ids from
colliding: a prompt's ids are its identity across a refresh and a mark, and two
sources that both call a row `1' would make the combined snapshot ambiguous."
  (unless (prompt-row? row)
    (refuse 'prompt-row-with-id "a row is a prompt row, not ~s" row))
  (%make-prompt-row (check-row-id 'prompt-row-with-id id)
                    (prompt-row-title row)
                    (prompt-row-detail row)
                    (prompt-row-attributes row)
                    (prompt-row-annotation row)
                    (prompt-row-action row)
                    (prompt-row-preview row)))

(define (prompt-row-with-annotation row annotation)
  "Return ROW with ANNOTATION as its margin text, and everything else unchanged.

A command that composes a row from another source uses this to add the fact its
own vocabulary supplies without rebuilding the row and risking a lost action."
  (unless (prompt-row? row)
    (refuse 'prompt-row-with-annotation "a row is a prompt row, not ~s" row))
  (%make-prompt-row (prompt-row-id row)
                    (prompt-row-title row)
                    (prompt-row-detail row)
                    (prompt-row-attributes row)
                    (check-text 'prompt-row-with-annotation "annotation" annotation)
                    (prompt-row-action row)
                    (prompt-row-preview row)))

;; A source's current rows.  A source is named so that a delivery from an older
;; query can be matched to the source that sent it; the prompt keeps the rows
;; apart until it renders, so source order is the source list's order.
(define-record-type <prompt-source>
  (%make-prompt-source name fetch rows)
  prompt-source?
  (name %source-name)
  (fetch %source-fetch)
  (rows %source-rows %set-source-rows!))

;; The prompt: the question, what has been typed, the rows from its sources,
;; the selected index, the row ids marked for a multi-action, the selected row's
;; preview, and the queue an asynchronous source writes from another thread.
;;
;; The queue and its mutex are the only fields a thread other than the prompt's
;; owner writes.  The delivery procedure appends and returns; `prompt-tick!'
;; swaps the queue under the same mutex and applies what it took.  The owner
;; reads rows, selection and marks, so a renderer never races a source.
(define-record-type <prompt>
  (%make-prompt title limit query selected rows sources marks preview total
                generation queue mutex open?)
  prompt?
  (title prompt-title)
  (limit prompt-limit)
  (query prompt-input %set-prompt-query!)
  (selected %prompt-selected %set-prompt-selected!)
  (rows %prompt-rows %set-prompt-rows!)
  (sources %prompt-sources %set-prompt-sources!)
  (marks %prompt-marks %set-prompt-marks!)
  (preview %prompt-preview %set-prompt-preview!)
  (total %prompt-total %set-prompt-total!)
  (generation %prompt-generation %set-prompt-generation!)
  (queue %prompt-queue %set-prompt-queue!)
  (mutex %prompt-mutex)
  (open? %prompt-open? %set-prompt-open?!))

(define (prompt-selected-index prompt)
  "Return the zero-based index of PROMPT's selected visible row."
  (%prompt-selected prompt))

(define* (make-prompt #:key (title "Prompt") (limit 10))
  "Return an open prompt titled TITLE that shows at most LIMIT rows.

LIMIT is a positive whole number.  The prompt starts with no source, no input,
no row selected and no row marked; a caller adds sources with
`prompt-add-source!' and starts them with `prompt-refresh!'."
  (unless (and (string? title) (> (string-length title) 0))
    (refuse 'make-prompt "a prompt's title is a non-empty string, not ~s" title))
  (unless (and (integer? limit) (> limit 0))
    (refuse 'make-prompt "a prompt's limit is a positive whole number, not ~s" limit))
  (%make-prompt title limit "" 0 '() '() '() #f 0 0 '() (make-mutex) #t))

;; The visible rows of PROMPT, in source order, after the query filter and the
;; top-N limit.  The limit is applied after the filter, because a prompt shows
;; the first rows a person can see, not the first rows a source emitted.
(define (prompt-rows prompt)
  "Return the rows PROMPT shows now, best first and at most its limit."
  (%prompt-rows prompt))

(define (prompt-total prompt)
  "Return how many rows match PROMPT's input, before the limit.

The visible rows are the first of these; a chrome draws `selected/total' from
this and the selection, which is the count a vertical completion list shows even
when it cannot fit every match on screen."
  (%prompt-total prompt))

;; The three fields an orderless term searches, with the weight each earns.  A
;; title match is the strongest claim on a row, a detail match is what the row is
;; about, and an annotation match is a fact beside it -- Marginalia's margin is
;; searchable, but it does not outrank the row itself.  The gaps are wider than
;; the largest match-quality bonus (60 for an exact field plus 18 for position and
;; a word start), so the field order is strict: a title substring beats a detail
;; exact match, and a detail substring beats an annotation exact match.
(define (row-fields row)
  (list (cons 300 (prompt-row-title row))
        (cons 200 (prompt-row-detail row))
        (cons 100 (prompt-row-annotation row))))

;; Every row whose score is not #f, as `(score index row)' triples.  The index is
;; the row's place in source order, and the only tie-break: two equally good rows
;; stay in the order their sources offered them.
(define (scored-rows terms rows)
  (let loop ((remaining rows) (index 0) (scored '()))
    (cond
      [(null? remaining) (reverse scored)]
      [else
        (let ((score (orderless-score terms (row-fields (car remaining)))))
          (loop (cdr remaining)
                (+ index 1)
                (if score
                  (cons (list score index (car remaining)) scored)
                  scored)))])))

;; The matching rows, best first.  A score sorts descending, and an index sorts
;; ascending when two scores are equal, so the order is stable and predictable.
(define (rank-rows terms rows)
  (map (lambda (entry) (list-ref entry 2))
       (sort (scored-rows terms rows)
             (lambda (left right)
               (let ((left-score (list-ref left 0))
                     (right-score (list-ref right 0)))
                 (cond
                   [(> left-score right-score) #t]
                   [(< left-score right-score) #f]
                   [(< (list-ref left 1) (list-ref right 1)) #t]
                   [else #f]))))))

;; The rows to show and the total that matched, as a pair.  An empty query is
;; not a filter: every row is shown in source order, and the total is every row.
;; A non-empty query is parsed once and every row scored with the same terms.
(define (visible-rows prompt)
  (let* ((rows (append-map %source-rows (%prompt-sources prompt)))
         (terms (orderless-parse (prompt-input prompt)))
         (matching (if (null? terms) rows (rank-rows terms rows)))
         (limit (min (prompt-limit prompt) (length matching))))
    (cons (take matching limit) (length matching))))

;; The preview a row states, or the result of its preview procedure.  It is
;; derived rather than stored by the source, and a procedure that throws leaves
;; the caller to decide what to commit: computing a preview never mutates the
;; prompt.
(define (preview-of-row row)
  (and row
    (let ((preview (prompt-row-preview row)))
      (cond
        [(not preview) #f]
        [(string? preview) preview]
        [else
          (let ((answer (preview row)))
            (unless (or (not answer) (string? answer))
              (refuse 'prompt-preview
                      "a prompt row's preview procedure returned ~s, not a string or #f"
                      answer))
            answer)]))))

(define (prompt-selected-row prompt)
  "Return the row PROMPT has selected, or #f when it has no visible row."
  (and (pair? (prompt-rows prompt))
    (list-ref (prompt-rows prompt) (prompt-selected-index prompt))))

;; Throw away the visible snapshot, keeping index 0 and no preview.  A refresh
;; clears before asking sources, and clears again when an answer is refused, so
;; a failure can never leave rows selected under a query they were not filtered
;; for, and never leaves an index the host would reject as out of range.
(define (clear-visible! prompt)
  (%set-prompt-rows! prompt '())
  (%set-prompt-selected! prompt 0)
  (%set-prompt-preview! prompt #f)
  (%set-prompt-total! prompt 0)
  prompt)

;; Select INDEX, deriving its preview first.  A preview procedure that throws
;; leaves the old selection and preview untouched rather than committing half a
;; selection.  INDEX must name a visible row.
(define (select-index! prompt index)
  (let ((preview (preview-of-row (list-ref (prompt-rows prompt) index))))
    (%set-prompt-selected! prompt index)
    (%set-prompt-preview! prompt preview)
    prompt))

;; Publish the visible rows and derive the preview from the new selection.  The
;; preview is computed before any state changes, so a throwing preview procedure
;; cannot leave new rows beside an old preview.
(define (publish-rows! prompt)
  (let* ((visible (visible-rows prompt))
         (rows (car visible))
         (index (if (or (null? rows) (>= (prompt-selected-index prompt) (length rows)))
                  0
                  (prompt-selected-index prompt)))
         (preview (preview-of-row (and (pair? rows) (list-ref rows index)))))
    (%set-prompt-rows! prompt rows)
    (%set-prompt-selected! prompt index)
    (%set-prompt-preview! prompt preview)
    (%set-prompt-total! prompt (cdr visible))
    prompt))

(define (prompt-preview prompt)
  "Return the selected row's preview string, or #f when it has none."
  (%prompt-preview prompt))

(define (prompt-set-input! prompt query)
  "Set PROMPT's orderless query to QUERY, refresh its sources and return it.

QUERY is a string.  The selection returns to the first visible row, because the
row that was selected may no longer be in the filtered list."
  (check-open 'prompt-set-input! prompt)
  (unless (string? query)
    (refuse 'prompt-set-input! "a prompt's input is a string, not ~s" query))
  (%set-prompt-query! prompt query)
  (%set-prompt-selected! prompt 0)
  (prompt-refresh! prompt))

(define (prompt-select! prompt index)
  "Select the visible row at INDEX and return the prompt.

INDEX is zero-based and must name a visible row; a prompt with no rows refuses
every index, because there is nothing to select."
  (check-open 'prompt-select! prompt)
  (let ((count (length (prompt-rows prompt))))
    (unless (and (integer? index) (>= index 0) (< index count))
      (refuse 'prompt-select!
              "the prompt has ~a visible row(s), and index ~s is not one of them"
              count index))
    (select-index! prompt index)))

(define (wrap-selection prompt delta)
  (let ((count (length (prompt-rows prompt))))
    (when (> count 0)
      (select-index! prompt
                     (modulo (+ (prompt-selected-index prompt) delta) count))))
  prompt)

(define (prompt-next! prompt)
  "Select the next visible row, wrapping from the last to the first."
  (check-open 'prompt-next! prompt)
  (wrap-selection prompt 1))

(define (prompt-previous! prompt)
  "Select the previous visible row, wrapping from the first to the last."
  (check-open 'prompt-previous! prompt)
  (wrap-selection prompt -1))

(define (check-source-name procedure value)
  (unless (symbol? value)
    (refuse procedure "a prompt source's name is a symbol, not ~s" value))
  value)

(define (source-with-name prompt name)
  (find (lambda (source) (eq? (%source-name source) name))
        (%prompt-sources prompt)))

(define (prompt-add-source! prompt name fetch)
  "Add the source NAME, whose FETCH offers rows, and return the prompt.

FETCH is called as @code{(FETCH QUERY DELIVER)} on every refresh.  A
synchronous source returns a list of prompt rows; an asynchronous source
returns #f immediately and calls @code{(DELIVER ROWS)} later, normally from
another thread.  Adding a source does not ask it for rows; `prompt-refresh!'
starts every source, so a caller can compose a prompt before opening it."
  (check-open 'prompt-add-source! prompt)
  (check-source-name 'prompt-add-source! name)
  (unless (procedure? fetch)
    (refuse 'prompt-add-source! "a prompt source's fetch is a procedure, not ~s" fetch))
  (when (source-with-name prompt name)
    (refuse 'prompt-add-source! "a prompt already has a source named ~s" name))
  (%set-prompt-sources! prompt
                        (append (%prompt-sources prompt)
                                (list (%make-prompt-source name fetch '()))))
  prompt)

;; Append one asynchronous delivery to the queue.  The mutex is held for one
;; cons, never while a source runs or a row is rendered.
(define (enqueue-delivery! prompt generation source rows)
  (let ((mutex (%prompt-mutex prompt)))
    (lock-mutex mutex)
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        ;; Check under the lock: a source that delivers after `prompt-close!' must
        ;; not leave an entry that can never be applied.  A delivery that was
        ;; already queued is dropped by `prompt-tick!' because the prompt is shut.
        (when (prompt-open? prompt)
          (%set-prompt-queue! prompt
                              (cons (list generation source rows)
                                    (%prompt-queue prompt)))))
      (lambda () (unlock-mutex mutex)))))

(define (check-rows procedure value)
  (unless (and (list? value) (every prompt-row? value))
    (refuse procedure "a prompt source answers a list of prompt rows, not ~s" value))
  value)

;; A row id is the row's identity across a refresh and a mark, so two rows may
;; not share one: a mark would otherwise select both and the action runner would
;; have to guess which action the user meant.  Refuse the snapshot before any
;; source's rows are replaced, so a broken source cannot leave a half-applied
;; answer behind.
;; The first id offered twice, or #f when every row has its own.  One rule for
;; both the refusing path and the boolean one, so they cannot drift.
(define (duplicate-row-id rows)
  ;; A hash set, not a list and `member': a 10k-row source is the size the
  ;; prompt budget names, and the quadratic scan spent over a second on it.
  (let ((seen (make-hash-table)))
    (let loop ((rows rows))
      (cond
        [(null? rows) #f]
        [(hash-ref seen (prompt-row-id (car rows)))
         (prompt-row-id (car rows))]
        [else
          (hash-set! seen (prompt-row-id (car rows)) #t)
          (loop (cdr rows))]))))

(define (check-unique-row-ids procedure rows)
  (let ((duplicate (duplicate-row-id rows)))
    (when duplicate
      (refuse procedure
              "two prompt rows share the id ~s; a row id must name one row"
              duplicate)))
  rows)

(define (unique-row-ids? rows)
  (not (duplicate-row-id rows)))

(define (ask-source source query deliver)
  ;; A source is a caller's code, and a source that raises must not take the
  ;; prompt's owner down with it.  Its rows for this refresh stay empty, which is
  ;; the same honest answer as a source that offered nothing.
  (catch #t
         (lambda () ((%source-fetch source) query deliver))
         (lambda (key . arguments) #f)))

(define (prompt-refresh! prompt)
  "Ask every source for rows for the prompt's current input.

A synchronous source's list is applied before this returns.  An asynchronous
source returns #f and its delivery is applied by `prompt-tick!'; this procedure
does not wait for it.  Refreshing starts a new generation, so a delivery for an
older query is ignored even if it arrives after this call.  A source that raises
contributes no row for this refresh; it does not abort the other sources.  A
snapshot whose rows share an id is refused before any source's rows are replaced."
  (check-open 'prompt-refresh! prompt)
  (let* ((generation (+ (%prompt-generation prompt) 1))
         (query (prompt-input prompt)))
    ;; Start the new generation and clear before asking any source.  If a source
    ;; answers malformed rows, or a row has a duplicate id, or a preview procedure
    ;; throws, the catch below clears again and rethrows: the prompt is left with
    ;; no rows, index 0 and no preview -- a state the host always accepts -- never
    ;; with old rows under a new query or an index past the end of an empty list.
    (%set-prompt-generation! prompt generation)
    (clear-visible! prompt)
    (catch #t
           (lambda ()
             ;; Collect first and replace second: a malformed answer must not leave
             ;; the prompt showing the previous query while half its sources moved.
             (let ((answers
                    (map (lambda (source)
                           (let ((answer (ask-source source query
                                                     (lambda (rows)
                                                       (enqueue-delivery! prompt generation
                                                                          (%source-name source)
                                                                          rows)))))
                             (cons source (and answer (check-rows 'prompt-refresh! answer)))))
                         (%prompt-sources prompt))))
               (check-unique-row-ids 'prompt-refresh!
                                     (append-map (lambda (answer) (or (cdr answer) '()))
                                                 answers))
               (for-each (lambda (answer)
                           (%set-source-rows! (car answer) (or (cdr answer) '())))
                         answers)
               (publish-rows! prompt)))
           (lambda (key . arguments)
             (clear-visible! prompt)
             (apply throw key arguments)))))

(define (prompt-tick! prompt)
  "Apply asynchronous deliveries that have arrived and return whether any did.

Deliveries for a query older than the prompt's current generation are dropped:
they describe rows the user has already typed past.  A malformed delivery, or one
whose rows share an id with another source, is ignored rather than allowed to
break the prompt loop; a source is not trusted to be the prompt's memory."
  (and (prompt-open? prompt)
    (let ((taken '())
          (mutex (%prompt-mutex prompt)))
      (lock-mutex mutex)
      (dynamic-wind
        (lambda () #t)
        (lambda ()
          (set! taken (%prompt-queue prompt))
          (%set-prompt-queue! prompt '()))
        (lambda () (unlock-mutex mutex)))
      (let ((applied? #f))
        ;; The queue is newest-first because enqueueing conses.  Apply it oldest
        ;; first so that a source which delivered two answers in one tick leaves
        ;; its newest answer visible, not the one it replaced.
        (for-each
         (lambda (delivery)
           (when (and (list? delivery) (= (length delivery) 3))
             (let ((generation (list-ref delivery 0))
                   (name (list-ref delivery 1))
                   (rows (list-ref delivery 2)))
               (when (and (= generation (%prompt-generation prompt))
                       (list? rows)
                       (every prompt-row? rows))
                 (let ((source (source-with-name prompt name)))
                   (when source
                     (let ((candidate
                            (append (append-map
                                     %source-rows
                                     (filter (lambda (other)
                                               (not (eq? (%source-name other) name)))
                                             (%prompt-sources prompt)))
                                    rows)))
                       (when (unique-row-ids? candidate)
                         (%set-source-rows! source rows)
                         (set! applied? #t)))))))))
         (reverse taken))
        (when applied?
          ;; A preview procedure can throw after a source has delivered.  Keep
          ;; the prompt in the empty coherent state rather than leaving new
          ;; source rows beside old visible rows and an old preview.
          (catch #t
                 (lambda () (publish-rows! prompt))
                 (lambda (key . arguments)
                   (clear-visible! prompt)
                   (apply throw key arguments))))
        applied?))))

(define (prompt-toggle-mark! prompt)
  "Mark the selected row, or unmark it when it is already marked, and return the prompt.

Marks are row ids, so a refresh or a different filter keeps a mark on the row
it was put on; a row that is no longer offered keeps its mark until it is
toggled again, which lets a multi-action outlive a narrowed query."
  (check-open 'prompt-toggle-mark! prompt)
  (let ((row (prompt-selected-row prompt)))
    (unless row
      (refuse 'prompt-toggle-mark! "the prompt has no selected row to mark"))
    (let ((id (prompt-row-id row)))
      (%set-prompt-marks!
       prompt
       (if (member id (%prompt-marks prompt))
         (delete id (%prompt-marks prompt))
         (append (%prompt-marks prompt) (list id)))))
    prompt))

(define (prompt-marked? prompt row)
  "Answer whether ROW's id is marked in PROMPT."
  (and (prompt-row? row)
    (member (prompt-row-id row) (%prompt-marks prompt))
    #t))

(define (prompt-marks prompt)
  "Return the marked row ids, in the order they were marked."
  (%prompt-marks prompt))

(define (prompt-run! prompt)
  "Run the selected row's action, or every marked row's action, and return the results.

With marks, every marked row is run in mark order; the actions are checked
before any runs, so a marked row without an action refuses the whole operation
instead of leaving half a multi-action done.  If a marked row is no longer
offered, the run refuses rather than silently falling back to the selected row:
a mark is the user's decision, and a refresh must not redirect it.  With no
marks the selected row is run.  The results are a list in the same order."
  (check-open 'prompt-run! prompt)
  (let* ((all-rows (append-map %source-rows (%prompt-sources prompt)))
         (marks (%prompt-marks prompt))
         (marked (map (lambda (id)
                        (or (find (lambda (row)
                                    (equal? (prompt-row-id row) id))
                                  all-rows)
                          (refuse 'prompt-run!
                                  "the marked prompt row ~s is no longer offered"
                                  id)))
                      marks))
         (targets (if (pair? marks) marked
                    (let ((row (prompt-selected-row prompt)))
                      (if row (list row) '())))))
    (when (null? targets)
      (refuse 'prompt-run! "the prompt has no row selected or marked"))
    (for-each
     (lambda (row)
       (unless (procedure? (prompt-row-action row))
         (refuse 'prompt-run!
                 "the prompt row ~s has no action to run"
                 (prompt-row-id row))))
     targets)
    (map (lambda (row) ((prompt-row-action row) row)) targets)))

(define (prompt-close! prompt)
  "Close PROMPT and return it.

A closed prompt keeps its value for a caller that still holds it, but it no
longer accepts a merge from an asynchronous source and no longer runs an action;
the session drops it from what the chrome draws.  Closing twice is a no-op."
  (%set-prompt-open?! prompt #f)
  (let ((mutex (%prompt-mutex prompt)))
    (lock-mutex mutex)
    (dynamic-wind
      (lambda () #t)
      (lambda () (%set-prompt-queue! prompt '()))
      (lambda () (unlock-mutex mutex))))
  prompt)

(define (check-open procedure prompt)
  (unless (prompt-open? prompt)
    (refuse procedure "the prompt is closed"))
  prompt)

;; Turn ROW into the object the `prompt' event carries.  The row's id and text
;; are the core's; a mark is the prompt's, because the row itself does not own
;; the multi-selection.
(define (prompt-row-event prompt row)
  (list (cons "id" (prompt-row-id row))
        (cons "title" (prompt-row-title row))
        (cons "detail" (prompt-row-detail row))
        (cons "annotation" (prompt-row-annotation row))
        (cons "marked" (prompt-marked? prompt row))
        (cons "attributes" (map (lambda (attribute)
                                  (cons (symbol->string (car attribute))
                                        (cdr attribute)))
                                (prompt-row-attributes row)))))

(define (prompt-event prompt)
  "Return PROMPT as the `prompt' event message, or refuse when it is closed.

The message is an association list the transport can write as JSON: the title,
input and selected index, one object per visible row with its marks and
attributes, and the preview when there is one.  Keeping the wire shape here
means a caller never has to spell it twice, and M2-03 can send the result with
`ipc-send' unchanged."
  (check-open 'prompt-event prompt)
  (let ((preview (prompt-preview prompt)))
    (append
     (list (cons "event" "prompt")
           (cons "title" (prompt-title prompt))
           (cons "input" (prompt-input prompt))
           (cons "selected" (prompt-selected-index prompt))
           (cons "total" (prompt-total prompt))
           ;; A vector is a JSON array; a list of alists would be read as one
           ;; object by `(json)' and the schema requires an array.
           (cons "rows" (list->vector
                         (map (lambda (row) (prompt-row-event prompt row))
                              (prompt-rows prompt)))))
     (if preview (list (cons "preview" preview)) '()))))

(define (prompt-close-event)
  "Return the `prompt.close' event message."
  '(("event" . "prompt.close")))

(define (prompt-open? prompt)
  "Answer whether PROMPT is open."
  (%prompt-open? prompt))
