# ADR-107 — the tab tree: groups, collapse, rename, subtree close/reopen and drag re-parenting

- Status: accepted
- Date: 2026-12-30
- Milestone: M2-08 (the tab tree and the strip's tree gestures; v1.1.36)
- Related: ADR-094, ADR-098, ADR-104

## Context

The M1-09 tab forest already held parent links, and M1-10 added the tab
lifecycle.  Four things were still missing from M2-08: groups, collapse,
subtree close and reopen with their whole shape, and a keyboard-and-mouse way
to switch and re-parent tabs.  The strip protocol carried only flat rows with
an id, title, active flag, pin flag, depth and lifecycle, and `tab.click`
carried only `activate` and `close`.  A session datum held tabs and frames but
could lose a group, a custom name or a collapse flag.  The close of a parent
was refused, and `tab-move` could only reorder siblings.

The core owns the tree and the host draws the strip.  Any new tree state must
cross the wire and the session file without letting the host decide order or
selection, and every tree operation must have a keyboard command as well as a
strip gesture.

## Decision

**One tree, one id space.**  Tabs and groups are nodes in the workspace's node
vector and share its positive id counter.  A tab keeps its frame, views,
buffer, pin, lifecycle, custom name and collapse flag; a group keeps its name,
palette colour, collapse flag and parent and owns no frame or view.  A pinned
root tab cannot move into a group.  Grouping, ungrouping and re-parenting are
pointer changes and never reload a page.

**Collapse hides descendants from the strip, not the tree.**  `workspace-strip`
and `workspace-visible-tabs` skip descendants of a collapsed tab or group, and
`tab-next`/`tab-previous` walk the visible tabs.  `workspace-tabs` and
`workspace-nodes` still return the whole tree.  `tab-switch` lists every tab
with its group path, and choosing a hidden tab reveals its collapsed ancestors
before activation (activation through `activate-tab!` also reveals unless
called with `#:reveal? #f`).

**Subtree close is undoable.**  `tab-close` and a close click close the node and
every descendant, refusing only a subtree that holds every tab in the workspace.
The snapshot on the twenty-deep reopen stack stores every node and group with
its parent, order, name, colour, pin, collapse state, the active tab and the
outer parent/next-sibling link.  `tab-reopen` rebuilds fresh nodes, frames and
buffers, creates views and navigates only for the active tab, and leaves the
other tabs unloaded until activation; a remembered next sibling is kept only if
it is still a child of the restored parent, otherwise the branch appends under
the parent.  Empty group ancestors are pruned when their last child leaves by
close or re-parenting; closing an empty group directly is allowed, and a close
that empties ancestor groups includes them in the snapshot so reopen restores
them.  When `tab-close-subtree-confirm` is `#t`, closing a node with
descendants opens a two-row confirmation prompt first.

**Names and groups are commands and reader values.**  `tab-group`,
`tab-group-rename`, `tab-rename`, `tab-toggle-collapse` and `tab-reparent` join
`tab-switch` in the registry and in `C-x t` (`g`, `R`, `r`, `TAB`, `M`, `RET`);
`tab-reparent` is the keyboard equal of dragging.  `(anansi api)` gains the
group and name readers, the tree views, the strip tree accessors and the new
commands; the workspace mutators stay internal.

**Wire compatibility stays additive.**  `tab.strip` rows carry optional `kind`,
`collapsed`, `has-children`, `color`, `group-id`, `group-name` and
`group-color` fields; a peer that sends none gets tab/collapsed false/empty
defaults.  `tab.click` extends its action enum with `collapse` and `move` and
adds optional `target` (an id or null for the top-level end) and `placement`
(`before`, `after` or `into`).  The host validates the row and target against
the strip it last drew.  The GTK strip draws group headers with the group face
classes, collapse triangles, colour classes and a click on the triangle, and
implements drag sources/drop targets for before/after/into moves plus
accessibility description of groups and collapse.

**Session datum version 2.**  `session->sexp` writes `(version 2)` with a
`(group ...)` entry and `(name ...)`/`(collapsed ...)` clauses on tabs;
`session-restore!` still reads version 1 and fills those fields with defaults.
The session-file envelope stays version 1, so old files keep reading.  The
policy fixture and API reference are regenerated for the new keys and faces.

## Rejected options

- *A second tree protocol or host-owned group state.*  The core already owns
  order, pinning and activation; a host copy would race the strip and split
  policy.  Reusing `tab.strip` and `tab.click` keeps one source of truth.
- *Closing a parent by closing each child separately.*  That would multiply
  confirmations, lose one undo entry and race the active tab.  One snapshot and
  one close commit keep the branch atomic.
- *Reopening with the old view handles.*  Their views were destroyed; rebuilding
  fresh views under the restored buffers and loading lazily matches the session
  restore rule and avoids stale engine handles.
- *Storing groups only in the host or only in memory.*  Groups are session
  state; losing them on restart would make the tree a view preference rather
  than browser state.
