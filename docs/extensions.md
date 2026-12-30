# anansi — Extensions are Lisp modes

*There is no extension store, no JavaScript extension API and no packaged plugin
format.  The extension unit is a **mode**: a Guile Scheme file in the core that
declares keys, commands, hooks and the policy rules the host applies.*

That is the whole idea.  Anansi is already a live Lisp program; a mode is how a
piece of browser behaviour is written down, shared and turned on.  Ad blocking
is one of these files -- the `adblock` mode -- not a special subsystem bolted to
the side of the browser.

# Why modes instead of a plugin API

Three rules shape the extension story.

- **No Lisp in the frame loop.**  A mode never runs on every frame, every
  request or every content paint.  It states data -- request rules, content
  sheets and scripts, element-hint selectors -- that the core compiles into the
  policy bundle and the host applies.  The core decides and the host executes
  (see [the architecture](architecture.md)).
- **One public API.**  A mode imports `(anansi api)` for anansi's own types and
  procedures, and imports no internal anansi module.  The surface is fixed and
  tested, so an internal module can be refactored without breaking a mode; a name
  a mode needs is exported with a docstring.  Standard Guile modules such as
  `(srfi srfi-13)` or `(ice-9 format)` are fine.  See [the API reference](api.md)
  and the hackability contract in [the core](core.md).
- **Capabilities are declared and granted.**  A mode states what it needs from
  the closed vocabulary `network`, `filesystem`, `clipboard`, `page-write` and
  `process`.  Enabling a mode that asks for something not yet granted opens a
  prompt; the configuration's own `modes` row is the person's instruction and
  grants without asking.  This is a consent boundary, not a security sandbox:
  a mode is Scheme in the core process, so install files you trust.  [The
  security chapter](security.md) records the exact boundary.

# What ships today

Eight modes ship in `core/anansi/modes/` and are installed by
`core/anansi/modes.scm` at start-up.  They are ordinary consumers of
`(anansi api)`; the session has no special case for any of them.

| Mode | Keys | What it does | Declares |
| --- | --- | --- | --- |
| `adblock` | `C-c A` toggle, `C-c L` report | Compiles standard filter lists into host-pattern `block` rules and one generic element-hiding sheet | `network`, `filesystem` |
| `blocklist` | `C-c B` toggle, `C-c P` report | Refuses the host patterns in the `blocklist` row | `network` |
| `dark` | `C-c D` toggle | Injects a small `color-scheme` sheet so pages that ignore the system preference stay dark | `network` |
| `force-https` | `C-c H` toggle | Upgrades requests and sends a page that landed on `http://` to `https://` once | `network` |
| `reader` | `C-c R` toggle | Finds an article-like element and gives it a quiet column; leaves pages with no article alone | -- |
| `small-web` | `C-c W` toggle | Gives pages a 44rem measure, serif type and a quiet background | -- |
| `user-css` | `C-c U` toggle | Injects the stylesheet file named by the `user-css` row | `filesystem` |
| `zoom` | `C-c +`, `C-c -`, `C-c 0` | Three commands over the core's zoom bounds | -- |

Turn them on by name in the configuration:

```scheme
;; ~/.config/anansi/config.scm
(anansi! 'modes '(adblock reader zoom))
(anansi! 'adblock-lists '("/home/you/.local/share/anansi/easylist.txt"))
(anansi! 'adblock-allow '("example.org"))
```

`M-x describe-mode` shows what is enabled on the focused buffer, with each
mode's documentation, events, capabilities, granted capabilities, claimed keys
and any key conflicts.  A mode is per buffer, so a toggle in one tab does not
reach into another; the `modes` row enables its list on the start buffer at
start-up [see the manual](manual.md).

# Ad blocking as a worked example

`adblock` is the largest shipped extension and shows the pattern end to end.

1. **It reads configuration, not files, on the compile path.**  The mode's
   producer asks `(session-config session)` for the `adblock-lists` and
   `adblock-allow` rows.
2. **It compiles plain data.**  `core/anansi/adblock.scm` is a pure compiler:
   no file I/O, no process, no network.  `adblock-compile` turns Adblock
   Plus/EasyList text, hosts-file lines and bare hostnames into host-pattern
   `block` rules and at most one generic CSS sheet (`##selector`).  Exceptions
   (`@@||host^` and `adblock-allow`) win at compile time, and a subdomain of a
   blocked parent collapses into the parent.
3. **It hands those rules to the bundle.**  The mode's `#:intercept` and
   `#:content` producers return the compiler's rules; the host applies the same
   engine-neutral policy bundle it applies to every other mode, on every engine.
4. **It reports what it could not enforce.**  The request contract matches by
   host and the content contract applies a sheet page-wide, so rules with
   options, URL paths, site scopes, extended selectors and scriptlets are counted
   by reason in `adblock-skipped` and shown by `adblock-prompt` (`C-c L`)
   instead of being silently guessed at.  A file that cannot be read fails open
   and is named in that report, and the mode caches compilation per buffer on
   each file's modification time and size plus `adblock-allow`.
5. **It declares its reach.**  The mode asks for `network` and `filesystem`;
   enabling it manually prompts for both, and enabling it through `modes`
   records the configured grant.

The full decision record is [ADR-103](adr/103-adblocking-is-a-filter-list-compiled-by-the-core.md).
The compiler vocabulary is public: `adblock-compile`, `adblock-compilation?`,
`adblock-block-hosts`, `adblock-allow-hosts`, `adblock-hide-selectors`,
`adblock-skipped`, `adblock-intercept-rules` and `adblock-content-rules` are all
in `(anansi api)`, so another mode can compile a list without private APIs.

# Writing an extension

A mode is a module that exports one installer.  The installer defines the mode
and its commands in the session it is given; it does not enable the mode.
Here is a complete extension: a sheet that hides link underlines until the
pointer visits a link, with its own toggle under `C-c K`.

```scheme
(define-module (anansi modes calm-links)
  #:use-module (anansi api)
  #:export (define-calm-links-mode!))

(define %sheet
  "a { text-decoration: none; }\na:hover { text-decoration: underline; }")

(define (calm-links-rules session buffer mode)
  "Return the calm-links mode's content rules: one CSS sheet."
  (list (list (cons "kind" "css") (cons "text" %sheet))))

(define (calm-links-toggle session)
  "Turn the calm-links mode on or off for the focused buffer."
  (if (memq 'calm-links (buffer-modes (session-buffer session)))
    (disable-mode session 'calm-links)
    (enable-mode session 'calm-links)))

(define (define-calm-links-mode! session)
  "Define the calm-links mode and its toggle in SESSION."
  (let ((keys (make-keymap 'calm-links)))
    (define-key keys "C-c K" 'calm-links-toggle)
    (define-command (session-registry session) 'calm-links-toggle '()
      "Turn the calm-links mode on or off for the focused buffer."
      calm-links-toggle
      #:interactive '())
    (define-mode (session-modes session) 'calm-links
      "Hide link underlines until the pointer visits a link."
      #:keymap keys
      #:priority 10
      #:capabilities '()
      #:content calm-links-rules)))
```

A mode's declaration has the slots the shipped modes use:

- `#:keymap`: a keymap composed above the session key scheme.  Bind only
  chords the mode's commands need, and check `M-x describe-mode` for conflicts.
- `#:priority`: which mode wins a key or face conflict.  Higher wins; a later
  enable wins a tie.  Conflicts are reported, never silently dropped.
- `#:events`: host events whose hooks the mode cares about, such as
  `view.load-changed` or `view.url-changed`.
- `#:capabilities`: the closed capability list described above.
- `#:intercept`, `#:content` and `#:hints`: rule lists or pure producers called
  with `(session buffer mode)` when a bundle compiles.  Intercept actions are
  `block`, `upgrade` and `headers`; content kinds are `css` and `script` with
  `text` or `url`; hint rules include or exclude a CSS selector.
- `#:enable` and `#:disable`: optional callbacks that change another piece of
  session state, such as a faces change or a hook handler.

All commands a mode adds are ordinary commands: they take the session, carry a
docstring and appear in `M-x`.  Use hooks for events, `(anansi face)`'s
`defface` for chrome styling through `(anansi api)`, and `session-config` with
`config-value` to read an existing setting.  There is no separate extension
manifest and no private module to import.

# Loading your own extension

Today an extension is loaded at start-up, by the program that starts anansi:

1. Put the module file under `core/anansi/modes/` -- a module named
   `(anansi modes calm-links)` lives in `calm-links.scm` there -- and export its
   installer.
2. Add its module import and one `(cons 'calm-links define-calm-links-mode!)`
   entry to `shipped-modes` in `core/anansi/modes.scm`.  That program installs
   the shipped modes through `make-session`'s `#:install-modes`; a custom
   launcher can pass its own installer in the same slot, or combine it with
   `install-shipped-modes!`.
3. Enable it on start-up by name with `(anansi! 'modes '(calm-links))` on the
   start buffer, or turn it on and off with its own toggle command.  From
   Scheme, `enable-mode` and `disable-mode` enable or disable an installed mode
   on the focused buffer.

`M-x reload-config` applies the settings file and refreshes the rows a mode
reads, such as `adblock-lists` or `blocklist`, but the `modes` row is enabled
only at start-up: a reload does not sweep a mode on or off across open buffers.
Loading a brand-new source file at runtime is not built yet either; a fresh
module needs the program to install it at start-up.  A drop-in extension
directory is a natural next step, not a promise this release makes.

For the development workflow around the tree -- formatting, tests, docs and the
gate -- read [the hacking guide](hacking.md).

# What extensions do not do yet

- **No remote code and no scriptlets.**  The policy bundle has no scriptlet
  engine, no remote rule fetch and no per-site content scope; a mode can inject
  a `script` rule, but the ad blocker deliberately reports scriptlet lines
  rather than running them.
- **No extension marketplace or isolation process.**  Modes share the core's
  process and capabilities are declarations plus consent, not an OS sandbox.
- **A small policy vocabulary.**  The bundle's matchers grow one slice at a
  time (path and option matching, site-scoped sheets, allow actions are the
  obvious next ones); a mode that wants one today reports the gap instead of
  pretending it ran.
- **No unpackaged plugins from a website.**  Installing an extension means
  editing the checkout or embedding it in a launcher, which is the honest cost
  of a browser whose policy is its own source.
