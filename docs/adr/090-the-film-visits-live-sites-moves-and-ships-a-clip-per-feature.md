# ADR-090 — the film visits live sites, moves, and ships a clip per feature for the docs

- Status: accepted
- Date: 2026-12-18
- Milestone: documentation (the demo film; amends ADR-089)
- Related: ADR-089 (the film is a short GIF and a long video, one feature at a time), ADR-087 (smooth scrolling is eased in the host), ADR-070 (the film drives either engine), ADR-026 (the release ritual)

## Context

The film ADR-089 settled was honest and, on a README, a little quiet: every
page in it was one the script generated — a `data:` URL for the start page and
three `file://` pages — and every scene was a still held for a second or two.
Three things were missing.

**It never visited the web.**  The browser's whole job is to fetch pages over
the network, and a film that never loads one cannot show the thing the product
does: a real front page, a real article, a real site in a split.

**It did not move.**  A slideshow of settled states cannot show the host easing
a wheel over its frame clock, which is what =v1.1.12= added (ADR-087) and what
makes scrolling on a real page feel like the browser it is.

**It showed everything and nothing in particular.**  The manual describes
complex features in prose — the split and independent-buffer commands, the
which-key panel, the context menu that is a pointer menu or a Vertico prompt,
reader mode, find's count, the visit tree, DevTools.

A reader who wants to know what `C-x 4 b` *does* has to run the browser first.
The per-feature selection ADR-089 added is the mechanism such clips need, and
nothing used it.

## Options

1. **Keep the film local and still.**  Reproducible to the byte, and it shows a
   browser that does not browse.

   Rejected.
2. **Record the whole session continuously (a screencast).**

   It would move, but every pause, every keystroke and every slow load would be
   in the film at the speed the film ran, and the result would differ from run
   to run in ways no hold can smooth.  Rejected.
3. **Live sites, with motion captured as frames of its own, and one clip per
   feature for the docs.**

   The film's scenes stay settled states; a motion scene records the display
   while the wheel glides a page; the web scenes visit named live sites and wait
   for each page's own finished load; and `--by-feature DIR` writes one GIF per
   feature for the manual to embed.

## Decision

**Option 3.**

**The web scenes visit named live sites.**

`%web-sites` names `news.ycombinator.com`, the Wikipedia article on GNU Guile,
`srfi.schemers.org`, `guix.gnu.org` and `example.org`; each scene waits for that
page's own `view.load-changed … finished` line before it is captured, so a slow
network slows the film down instead of breaking it.

Because a run that keeps a web scene needs the network, the script probes the
sites at start-up (one `curl` request each) and refuses with a sentence that
names the site and the way out — `--feature` for a run that stays local.

A run that keeps no web scene (any feature without `web`) skips the web block
entirely and needs no network at all.  The manifest records that the film
visited live pages and which.

**A motion scene records frames.**  `motion` starts an `x11grab` recording of
the window at 30 frames a second while its thunk runs — the wheel glides the
front page down on the host's frame clock — and appends each frame to the film
as its own entry with a one-frame hold.

The video plays them at 30 fps and the GIF samples them at 12; a still holds for
its cut's duration and a frame holds for one frame, so a cut decides how long a
page is shown and never how fast it moves.

The manifest prints a motion scene as one line with its frame count, and the
assembler refuses a frame the work directory does not have rather than letting
ffmpeg's concat demuxer skip it into a silent gap.

**One film, three cuts of it.**  The short cut (what the README embeds) now opens
with the live front page, the scroll, the article and its reader mode before the
which-key panel and the config; the long cut plays every scene; and a *feature*
is a cut of its own for the docs.

**A clip per feature.**  `--by-feature DIR` films the whole session once and
writes one GIF per feature into DIR, each at `--gif-width` (720 for the docs),
each with its own manifest and SHA-256.

`maak doc-gifs` writes them into `resources/docs/` and `docs/manual.md` embeds
the ones a paragraph cannot carry: `buffers` (a split, an independent buffer and
the four `C-x 4` commands), `config` (the file and the reload), `which-key`,
`context-menu`, `palette`, `tabs`, `find`, `history`, `zoom`, `devtools`, `web`
and `start`.

A feature is the unit a doc needs, which is why the GIFs are cut along features
and not along scenes.

**Two tasks that re-record what is published.**

`maak reshot` runs the two sessions a release's media needs — the README's long
video and short GIF into `resources/`, then the per-feature clips into
`resources/docs/` — and `docs/hacking.md`'s checklist says when a change has to
call it: after a change a viewer would see, before `maak ci` and the release.

Neither is part of the gate: a film needs a display, a browser and the network.

## Alternatives

- **A local copy of every site the film visits.**  Rejected: it would be a
  second snapshot of the web to maintain, and it would make "the browser fetches
  a page" a claim about files the tree already has.
- **Motion captured by taking many stills with the still path.**  Rejected: each
  `x11grab` single-frame capture costs a few hundred milliseconds of start-up,
  so the film would move at two or three frames a second.
- **One GIF per scene.**  Rejected: a two-second loop per scene is a pile of
  clips nobody curates, where a per-feature clip is the unit a section of the
  manual needs.
- **An introductory title card.**  Rejected: it would be text the film's own
  pages already say, and a GIF cannot afford it.

## Consequences

The README's film now shows real pages fetched live, a page gliding under the
wheel, a Wikipedia article made quiet by reader mode, two sites in a split, and
the browser's own chrome around them — 29 scenes, 74 seconds, ~9.7 MB as H.264,
and 25 seconds / ~2 MB as the short GIF.

The manual gained twelve clips (~1.6 MB) where its prose described something
easier to show.

What that costs is named rather than hidden: the film is no longer reproducible
to the byte, because the pages it visits are live — the manifest records the
commit, the hash, the sites and the tools, and says so in a `network:` line; a
run without a network refuses by name unless it keeps only local scenes; and the
release's artifacts are now three jobs of one task (`maak reshot`) that a
contributor has to remember.

That last cost is why the checklist in `docs/hacking.md` and the bullet in
`docs/roadmap.md` exist: an agent that ships a visible feature is expected to
re-shoot the film and the clips before it cuts the release, not only to pass the
gate.

ADR-089's "no network" property is thereby narrowed, not broken: the gate, the
local scenes and every feature that does not carry the `web` tag still film with
no network at all.

## Update (v1.1.15) — the film shows the chrome, faster

The v1.1.14 film was still thin on the browser's own interface: the tab strip,
the preset prompt, the vertical strip and the frosted glass went by in a scene
each or not at all, and the splits were shown without the navigation that walks
them.

Two changes answer that, and they pull in opposite directions on purpose: the
film *covers more* and *holds each scene for less*.

**More of the chrome.**

The scene table grows from 29 to 40 and the short cut from 13 to 19.  New
scenes: `tabs-cycle` (recorded: the strip walked page by page through three live
tabs) and `tab-new` (M-x with the URL on the line, which is also the palette
collecting an argument); `preset-prompt`, `preset-vertical` (`emacs-vertical`:
the strip down the left, the Emacs interface's inverse mode line),
`preset-glass` (`chrome-glass`: CUA keys, browser chrome, frosted surfaces) and
`preset-back`; `glass-on` (`set-chrome-opacity 50` and `set-blur 24`, then a
right click on a live page) and `glass-off` (`toggle-frosted-glass`, the same
menu opaque); `split-right` (`C-x 3`) and `split-nav` (recorded: the four
windmove chords walking three panes, including a direction with no pane in it,
which does not wrap).

Two features join the film's list — `preset` and `glass` — and `vertical` with
them, so `--by-feature` writes fifteen clips and the manual embeds `preset.gif`,
`glass.gif` and `vertical.gif` where a paragraph used to talk around them.

**Faster pacing.**  Every scene's hold is shorter than v1.1.14's and the long
cut's extra is a third of a second instead of eight tenths, so forty scenes fit
about seventy-five seconds: more is shown and each thing is shown for less time.

**Three motion scenes, not one.**  `%motion-scenes` now names `web-scroll`,
`tabs-cycle` and `split-nav`; the same `x11grab` frame recording plays each, so
the tab switch and the focus ring move in the video and are sampled in the GIF.

**The film checks its own typing.**  A burst of keys a busy display was
mid-frame on can arrive as a different line: the v1.1.14 film's find scene
forwarded "Lisp" to the engine as "Lpsi" and filmed "no match", and a palette
line the core could not read showed no rows at all and ran nothing.

The script now waits for the prompt's last published snapshot to show the rows
its line names before pressing Return — and retries the line up to three times
(`Escape`, reopen, type again) — and the find query is waited for in the
engine's own order (`view.command … find "Lisp"`).

Typing runs at 40 ms a key rather than 8.

**The README is Markdown.**  The film's caption and the video figure live in
`README.md` now; `scripts/docs-consistency.scm` reads it and checks Markdown
links the way it checks org ones.
