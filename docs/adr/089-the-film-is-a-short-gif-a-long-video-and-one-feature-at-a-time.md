# ADR-089 — the demo film is a short GIF, a long video, and one feature at a time

- Status: accepted
- Date: 2026-12-18
- Milestone: documentation (the demo film; follows ADR-070)
- Related: ADR-070 (the film drives either engine), ADR-026 (the release ritual), README.md the vision and design (the film is the first thing a reader sees)

## Context

`scripts/demo-gif.scm` filmed one session and wrote one artifact: a GIF of
twenty-four scenes, 960 pixels wide, 12 frames a second, 42 seconds long and 1.5
MB.

That file was the README's figure, and it was asked to be three things at once:
a glance-able loop for the top of a README, a complete tour of what the browser
does, and the only way to see any one feature move.

The scenes were also written inline: each capture named its own title and
duration at the call site, the assembler played every captured scene, and there
was no way to film, say, the which-key panel or Chrome DevTools without editing
the script.

A release that added one feature re-shot the whole GIF and rewrote the same
twenty-four lines to add a twenty-fifth.

Three facts about the outputs push in different directions:

- A GIF is a broadcast format from 1989: 256 colours, one-byte delays, and a
  frame rate a browser clamps.  At 960 pixels it embeds anywhere and reads on a
  phone; at the window's 1280 it is either enormous or a dithered smear.
- A *video* is where quality lives: H.264 at the window's own width, 30 frames a
  second, a CRF that is visually transparent on flat chrome, and a file a
  browser can start playing before it has all of it.

  It is also what a reader who wants to *watch* the browser, not glance at it,
  wants.
- A film of one feature is mostly a *selection* problem, not a capture problem:
  a scene's state is built by the scenes before it, so the session has to drive
  all of them whatever is kept.

## Options

1. **Keep one GIF and lower its frame rate or size to make room for a video.**
   The README would show a video above or beside a GIF that had become a
   thumbnail; two artifacts with no shared source of truth.
2. **Film twice — one run for the GIF, one for the video.**  Twice the wall
   clock, twice the browser sessions, and two artifacts that agree only if
   nothing changed between the runs.
3. **A scene table with cuts and a selection.**

   Each scene has an id, a title, a short-cut hold and its features; a *cut* is
   a named list of scenes with a hold rule; a *selection* narrows a run to a
   feature or a list of ids; and one run captures the scenes its outputs need
   and assembles the format it asked for.
4. **A separate script per feature.**  Every feature would need its own filming
   script, and its own copy of the session's setup, display, window sizing and
   teardown.

## Decision

**Option 3: one session, a scene table, two cuts, two formats, and a selection.**

**The scenes are a table.**  `%scene-table` holds, per scene, its id, the line a
manifest prints, how long the short cut holds it, and the features it belongs to
(`which-key`, `palette`, `buffers`, `tabs`, `context-menu`, `config`, `zoom`,
`history`, `find`, `devtools`).

`film` names only ids, so a scene's title, hold and features are stated once;
the table is what `--list` prints and what `--scenes`/`--feature` validate
against.

**Two cuts.**  The *short cut* is the fourteen scenes a README embeds — one per
idea — and the *long cut* is every scene with each hold extended by 0.8 s, so the
video reads at a pace a person can follow.  A cut owns both which scenes play
and how long each is held; nothing else in the script knows a duration.

**Two formats, one capture.**  `--format gif` writes the GIF (960 wide, 12 fps,
one palette built from the film's own colours), `--format video` writes the
video (libx264, slow preset, CRF 17, 30 fps, yuv420p, `+faststart`, at the
window's own width), and `--format both` writes both from one session.

Each output takes its own cut by default — the GIF the short one, the video the
long one — and `--cut short|long` overrides that for every output a run writes.

**A selection narrows a run without shortening it.**  `--scenes id,id` and
`--feature NAME` pick the scenes a run keeps; the session still plays every
step, because a scene's state is built by the ones before it, and the scenes not
selected are simply not captured.

Both outputs then play the selection (with the short holds).  `--list` prints
the scenes, the features and the cuts, so a feature's id and its scenes are one
command away.

`ANANSI_FILM_FEATURE`, `ANANSI_FILM_SCENES` and `ANANSI_FILM_FORMAT` are the
same choices for a `maak` task, which takes no arguments of its own.

**The README shows the video.**

The figure at the top of `README.md` embeds `resources/anansi-demo.mp4` (an HTML
`<video>` with `controls`, `muted` and `playsinline`, in a `#+begin_html` block)
and links the short GIF beside it, so a reader who cannot play the video still
has the loop and both files are reachable.

`resources/anansi-demo.gif` stays published as the short version rather than
being replaced: it is what a chat or a forge that cannot play video can embed.

**What each output records.**  Every output gets its own manifest and SHA-256,
naming the format, the cut, the scenes and holds that played, how many scenes
were captured of how many played, the codec or palette parameters, the window
rectangle, the engine, the git commit and the tools that made it.

## Alternatives

- **Embed the video *and* keep the GIF as the figure.**  Rejected because the
  README's first screen would then carry two versions of the same film, and the
  GIF is the weaker copy of the same content.
- **A GIF of the long cut at a higher width.**  Rejected: twenty-four scenes at
  1280 wide is tens of megabytes of dithered colour, where the video of the same
  cut is six and sharper.
- **Capture only the selected scenes by skipping the steps before them.**
  Rejected: a scene is a state the session reached, not a page the script can
  open cold; skipping the steps would film an empty window or a different page.
- **One GIF per feature, committed to `resources/`.**  Rejected: eleven more
  binary artifacts that go stale on the next chrome change, when the thing that
  was actually hard was the selection.

## Consequences

One command films the browser once and writes both the loop a README embeds and
the video a reader watches, from the same captures.

`maak gif` and `maak video` are the two halves,
`ANANSI_FILM_FEATURE=<name> maak gif` is a feature's GIF in one command, and a
new scene is a table row plus one `(scene 'id)` call instead of a title, a
duration and a place in a list of captures.

The costs are named: the long cut is longer than the GIF was (twenty-four
scenes, 61.5 s of holds) and the video is a slideshow of settled scenes rather
than a continuous screen recording — motion happens between the captures, not in
them, which is what keeps it deterministic and reviewable.

The `<video>` is raw HTML in a `#+begin_html` block: a reader that keeps HTML
plays it, one that does not ignores the block, so the figure links both files in
plain Org markup underneath it as well.

## Update 2026-12-18: the README's figure is the GIF, and it plays

The decision above had the README's figure embed `resources/anansi-demo.mp4` in
a raw `<video>` tag.

On GitHub that tag is stripped by the Markdown sanitizer: the rendered README
showed the caption and the links and no film at all (seen in the front page on
2026-12-18), so the "one reader that plays it" in the consequences was the one
reader the project's front page is not.

The figure is now the animated GIF, in Markdown image syntax, linking the long
film:

```markdown
[![anansi's window in motion: the short film](resources/anansi-demo.gif)](resources/anansi-demo.mp4)
```

An animated image is what every Markdown renderer plays inline -- a forge's
sanitizer keeps `![]()`, and a checkout's viewer shows it too -- and clicking it
opens the H.264 film with all forty scenes.  Both files stay published; the link
line under the caption names the MP4, the GIF, a feature clip and the manual.

Nothing else in the two cuts or the `maak` tasks changes.

## Update 2026-12-18: live sites, motion, and a clip per feature

ADR-090 amends this record's "no network" property and its "slideshow of settled
scenes": the film now visits named live sites (Hacker News, a Wikipedia article,
SRFI, guix.gnu.org, example.org), a *motion* scene records the display while the
wheel glides a page on the host's frame clock (ADR-087), and `--by-feature DIR`
writes one GIF per feature so the manual can embed the clip a paragraph cannot
carry.

The two cuts and the two formats this record settled are unchanged; what changed
is what the scenes contain and how many places the same film is cut into.  A run
that keeps no web scene still films with no network at all.
