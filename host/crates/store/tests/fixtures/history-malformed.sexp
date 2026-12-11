;; anansi-store -- a history file a rebuild must refuse, and why.
;;
;; Every line here is legitimate except the one marked: the second node writes a
;; `(canonical ...)' field, which is M4-04's column and not part of
;; `anansi-history' version 1.  A reader that skipped it would index a file it did
;; not understand -- and a rebuild replaces the visit table, so "skipped" means
;; "lost".  The test asserts the refusal names both the field and the node.
(anansi-history
 (version 1)
 (node (id 1) (parent #f) (url "https://example.org/") (title "Example")
       (at 1769260323) (engine chromium) (visits 1))
 (node (id 2) (parent 1) (url "https://example.org/a") (title "A")
       (canonical "https://example.org/a/") (at 1769260331) (engine chromium)
       (visits 1)))
