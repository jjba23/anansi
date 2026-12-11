;; anansi-store -- a canonical history file with the shapes a fixture has to carry.
;;
;; `docs/core.org' Section 4.5 rule 4 asks for a round-trip fixture "with
;; branches, duplicate URLs, quotes and non-ASCII titles", and this is that file in
;; miniature: two branches under one root, the same URL visited twice (ids 3 and 6,
;; which is what a sibling merge keys on and what the index must still store
;; twice), a title with escaped quotes in it, and titles in three scripts.  A
;; search that reads a title back out of SQLite has to agree with what is written
;; here, character for character.
(anansi-history
 (version 1)
 ; the session's first page
 (node (id 1) (parent #f) (url "https://example.org/") (title "Example")
       (at 1769260323) (engine chromium) (visits 1))
 ; the left branch: a page and its child
 (node (id 2) (parent 1) (url "https://example.org/lisp") (title "A \"Lisp\" browser")
       (at 1769260331) (engine chromium) (visits 1))
 (node (id 3) (parent 2) (url "https://example.org/shared")
       (title "Shared page, 日本語") (at 1769260340) (engine chromium) (visits 1))
 ; the right branch: back to the root and elsewhere, which is what makes a sibling
 (node (id 4) (parent 1) (url "https://example.org/python")
       (title "A Python browser — Ελληνικά") (at 1769260350) (engine chromium)
       (visits 2))
 (node (id 5) (parent 4) (url "https://example.org/python/docs")
       (title "Docs") (at 1769260360) (engine chromium) (visits 1))
 ; the same address reached again from a different page
 (node (id 6) (parent 5) (url "https://example.org/shared")
       (title "Shared page, 日本語 (reached again)") (at 1769260370)
       (engine chromium) (visits 1)))
