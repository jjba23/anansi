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
reader mode, find's count, the visit tree, DevTools.  A reader who wants to know
what `C-x 4 b` *does* has to run the browser first.  The per-feature selection
ADR-089 added is the mechanism such clips need, and nothing used it.

## Options

1. **Keep the film local and still.**  Reproducible to the byte, and it shows a
   browser that does not browse.  Rejected.
2. **Record the whole session continuously (a screencast).**  It would move, but
   every pause, every keystroke and every slow load would be in the film at the
   speed the film ran, and the result would differ from run to run in ways no
   hold can smooth.  Rejected.
3. **Live sites, with motion captured as frames of its own, and one clip per
   feature for the docs.**  The film's scenes stay settled states; a motion
   scene records the display while the wheel glides a page; the web scenes
   visit named live sites and wait for each page's own finished load; and
   `--by-feature DIR` writes one GIF per feature for the manual to embed.

## Decision

**Option 3.**

**The web scenes visit named live sites.**  `%web-sites` names
`news.ycombinator.com`, the Wikipedia article on GNU Guile, `srfi.schemers.org`,
`guix.gnu.org` and `example.org`; each scene waits for that page's own
`view.load-changed … finished` line before it is captured, so a slow network
slows the film down instead of breaking it.  Because a run that keeps a web
scene needs the network, the script probes the sites at start-up (one `curl`
request each) and refuses with a sentence that names the site and the way out —
`--feature` for a run that stays local.  A run that keeps no web scene (any
feature without `web`) skips the web block entirely and needs no network at all.
The manifest records that the film visited live pages and which.

**A motion scene records frames.**  `motion` starts an `x11grab` recording of
the window at 30 frames a second while its thunk runs — the wheel glides the
front page down on the host's frame clock — and appends each frame to the film
as its own entry with a one-frame hold.  The video plays them at 30 fps and the
GIF samples them at 12; a still holds for its cut's duration and a frame holds
for one frame, so a cut decides how long a page is shown and never how fast it
moves.  The manifest prints a motion scene as one line with its frame count, and
the assembler refuses a frame the work directory does not have rather than
letting ffmpeg's concat demuxer skip it into a silent gap.

**One film, three cuts of it.**  The short cut (what the README embeds) now opens
with the live front page, the scroll, the article and its reader mode before the
which-key panel and the config; the long cut plays every scene; and a *feature*
is a cut of its own for the docs.

**A clip per feature.**  `--by-feature DIR` films the whole session once and
writes one GIF per feature into DIR, each at `--gif-width` (720 for the docs),
each with its own manifest and SHA-256.  `maak doc-gifs` writes them into
`resources/docs/` and `docs/manual.org` embeds the ones a paragraph cannot
carry: `buffers` (a split, an independent buffer and the four `C-x 4` commands),
`config` (the file and the reload), `which-key`, `context-menu`, `palette`,
`tabs`, `find`, `history`, `zoom`, `devtools`, `web` and `start`.  A feature is
the unit a doc needs, which is why the GIFs are cut along features and not along
scenes.

**Two tasks that re-record what is published.**  `maak reshot` runs the two
sessions a release's media needs — the README's long video and short GIF into
`resources/`, then the per-feature clips into `resources/docs/` — and
`docs/hacking.org`'s checklist says when a change has to call it: after a change
a viewer would see, before `maak ci` and the release.  Neither is part of the
gate: a film needs a display, a browser and the network.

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
and 25 seconds / ~2 MB as the short GIF.  The manual gained twelve clips
(~1.6 MB) where its prose described something easier to show.

What that costs is named rather than hidden: the film is no longer reproducible
to the byte, because the pages it visits are live — the manifest records the
commit, the hash, the sites and the tools, and says so in a `network:` line; a
run without a network refuses by name unless it keeps only local scenes; and the
release's artifacts are now three jobs of one task (`maak reshot`) that a
contributor has to remember.  That last cost is why the checklist in
`docs/hacking.org` and the bullet in `docs/roadmap.org` exist: an agent that
ships a visible feature is expected to re-shoot the film and the clips before it
cuts the release, not only to pass the gate.

ADR-089's "no network" property is thereby narrowed, not broken: the gate, the
local scenes and every feature that does not carry the `web` tag still film with
no network at all.
