;; anansi-store -- a small canonical history file.
;;
;; The shape is `docs/core.org' Section 4.5's: one `anansi-history' form, one
;; `(version 1)' header, and a `(node ...)' per navigation with the plainest
;; possible fields.  It is deliberately the smallest file that still has a branch
;; reader's questions: a root, a child, and a grandchild, so a subtree has an
;; order and a siblings query has a parent.  The em dash in the last title is
;; there so a test reads a title that is not ASCII back out of SQLite.
(anansi-history
 (version 1)
 (node (id 1) (parent #f) (url "https://example.org/") (title "Example")
       (at 1769260323) (engine chromium) (visits 1))
 (node (id 2) (parent 1) (url "https://example.org/lisp") (title "A Lisp browser")
       (at 1769260331) (engine chromium) (visits 3))
 (node (id 3) (parent 2) (url "https://example.org/lisp/news")
       (title "Lisp news — anansi") (at 1769260402) (engine chromium) (visits 1)))
