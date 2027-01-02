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

Seventeen modes ship in `core/anansi/modes/` and are installed by
`core/anansi/modes.scm` at start-up.  They are ordinary consumers of
`(anansi api)`; the session has no special case for any of them.  Nine of them
re-implement popular browser extensions as files in this tree: ClearURLs
(`clean-urls`), I don't care about cookies (`cookie-banner`), Grayscale the Web
(`grayscale`), High Contrast (`high-contrast`), AutoplayStopper (`no-autoplay`),
Image Block (`no-image`), Stop Animations (`no-motion`), NoScript (`no-script`)
and Disable WebGL (`no-webgl`).

| Mode | Keys | What it does | Declares |
| --- | --- | --- | --- |
| `adblock` | `C-c A` toggle, `C-c F` refresh, `C-c L` report | Compiles standard filter lists into `block`/`allow` request rules with matchers and generic or site-scoped element-hiding sheets | `network`, `filesystem` |
| `blocklist` | `C-c B` toggle, `C-c P` report | Refuses the host patterns in the `blocklist` row | `network` |
| `clean-urls` | `C-c Q` toggle | Drops known tracking query parameters and navigates once to the clean address | `network` |
| `cookie-banner` | `C-c O` toggle | Hides consent banners and clicks a site's own reject button when it has one | -- |
| `dark` | `C-c D` toggle | Injects a small `color-scheme` sheet so pages that ignore the system preference stay dark | `network` |
| `force-https` | `C-c H` toggle | Upgrades requests and sends a page that landed on `http://` to `https://` once | `network` |
| `grayscale` | `C-c G` toggle | Drains colour with a CSS filter on the page root | -- |
| `high-contrast` | `C-c C` toggle | Boosts contrast, underlines links and draws a visible keyboard focus ring | -- |
| `no-autoplay` | `C-c T` toggle | Pauses media and clears its `autoplay` attribute, now and as it is added | -- |
| `no-image` | `C-c I` toggle | Refuses image requests and hides the elements that would show a broken box | `network` |
| `no-motion` | `C-c M` toggle | Stops page animations, transitions and smooth scrolling | -- |
| `no-script` | `C-c S` toggle | Refuses external script requests; the page's inline scripts still run | `network` |
| `no-webgl` | `C-c V` toggle | Makes canvas and offscreen canvas refuse WebGL contexts | -- |
| `reader` | `C-c R` toggle | Finds an article-like element and gives it a quiet column; leaves pages with no article alone | -- |
| `small-web` | `C-c W` toggle | Gives pages a 44rem measure, serif type and a quiet background | -- |
| `user-css` | `C-c U` toggle | Injects the stylesheet file named by the `user-css` row | `filesystem` |
| `zoom` | `C-c +`, `C-c -`, `C-c 0` | Three commands over the core's zoom bounds | -- |

Turn them on by name in the configuration:

```scheme
;; ~/.config/anansi/config.scm
(anansi-config
  (modes '(adblock reader zoom))
  (adblock-lists '("/home/you/.local/share/anansi/easylist.txt"))
  (adblock-sources '("https://easylist.to/easylist/easylist.txt = /home/you/.local/share/anansi/easylist.txt"))
  (adblock-allow '("example.org")))
```

The `modes` row is the modes you want on every page.  For the ones whose answer
is the site -- reader on one publication, dark on the sites that never shipped a
theme, zoom on that one intranet -- write an `auto-rules` row instead: each entry
is `"PATTERN mode ..."`, where the pattern is a host (which covers its subdomains)
or an absolute URL prefix (ADR-109).

```scheme
(anansi-config
  (auto-rules '("example.com reader"          ; the host and its subdomains
                "https://example.com/docs zoom")))
```

The page that commits gets the modes its rules name, and a page that matches no
rule loses the modes a rule turned on; a mode you toggled by hand is never taken
away.  `M-x auto-rule-add` puts a rule in the running session, `M-x
auto-rule-delete` removes one, and `M-x list-auto-rules` shows every rule in force
with what it matches -- [the manual](manual.md) has the whole story.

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
   Plus/EasyList text, hosts-file lines and bare hostnames into `block` and
   `allow` request rules with optional path, page-domain, party and
   resource-type matchers, and generic or site-scoped CSS sheets.  Exceptions
   (`@@...`, site-scoped `#@#` and `adblock-allow`) become `allow` rules or
   narrower sheets, and a subdomain of a blocked parent collapses into the
   parent.
3. **It hands those rules to the bundle.**  The mode's `#:intercept` and
   `#:content` producers return the compiler's rules; the host applies the same
   engine-neutral policy bundle it applies to every other mode, on every engine.
4. **It reports what it could not enforce.**  Options the contract cannot
   express (other than `$domain=`, first/third-party and the eight resource
   types), negated types, regex or wildcard paths, extended selectors and
   scriptlets are counted by reason in `adblock-skipped` and shown by
   `adblock-prompt` (`C-c L`) instead of being silently guessed at.  A rule
   mixing `$domain=` includes with an exclude inside an include is skipped as
   `option` because WebKit cannot combine both page-domain conditions in one
   trigger; an exclude disjoint from every include is dropped.  A file that
   cannot be read fails open and is named in that report, and the mode caches
   compilation per buffer on each file's modification time and size plus
   `adblock-allow`.
5. **It declares its reach.**  The mode asks for `network` and `filesystem`;
   enabling it manually prompts for both, and enabling it through `modes`
   records the configured grant.
6. **It refreshes lists through a supervised job.**  `adblock-update` (`C-c F`)
   reads the `adblock-sources` rows (`"URL = PATH"`, `adblock-timeout`,
   `adblock-max-bytes`) and asks the host for a `fetch-list` job; the child
   downloads over HTTP(S) with a timeout and size cap, replaces each destination
   atomically only on success, keeps the old file on a refusal and names the
   failure.  The mode never fetches on the compile path and the downloaded list
   stays data for the pure compiler; `adblock-prompt` shows the last refresh
   time and result.

The full decision record is [ADR-103](adr/103-adblocking-is-a-filter-list-compiled-by-the-core.md),
and the refresh is [ADR-114](adr/114-the-filter-list-refresh-is-a-supervised-job.md).
The compiler vocabulary is public: `adblock-compile`, `adblock-compilation?`,
`adblock-block-hosts`, `adblock-allow-hosts`, `adblock-hide-selectors`,
`adblock-skipped`, `adblock-intercept-rules` and `adblock-content-rules` are all
in `(anansi api)`, so another mode can compile a list without private APIs.

# Writing an extension

A mode is a file that defines one mode and its commands in the session it is
given; it does not enable the mode.  Here is a complete user mode file: a sheet
that hides link underlines until the pointer visits a link, with its own toggle
under `C-c K`.

```scheme
;; ~/.config/anansi/modes/calm-links.scm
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
    #:content calm-links-rules))
```

A user mode file is a plain Scheme script, not a module: it has no
`define-module` and no exported installer.  The loader evaluates it in a fresh
module that has `(guile)` and `(anansi api)` available and the session bound as
`session`, so the file calls `define-mode`, `define-command` and `define-key`
directly.  Two files cannot see each other's helper definitions, and every file
sees the same public API a shipped mode uses.

The modes shipped with anansi keep the internal module-plus-installer shape:
`core/anansi/modes.scm` installs them through `make-session`'s
`#:install-modes`.  A custom launcher can pass its own installer in the same
slot; a user mode file does not need one.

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
  `block`, `allow`, `upgrade`, `redirect` and `headers`, with optional `path`,
  `domains`, `exclude-domains`, `party` and `types` matchers; content kinds are
  `css` and `script` with `text` or `url` and optional `sites` or
  `exclude-sites`; hint rules include or exclude a CSS selector.
- `#:enable` and `#:disable`: optional callbacks that change another piece of
  session state, such as a faces change or a hook handler.

All commands a mode adds are ordinary commands: they take the session, carry a
docstring and appear in `M-x`.  Use hooks for events, `(anansi face)`'s
`defface` for chrome styling through `(anansi api)`, and `session-config` with
`config-value` to read an existing setting.  There is no separate extension
manifest and no private module to import.

# Loading your own extension

Put a `.scm` file in `<config dir>/modes/`.  The configuration directory is the
directory holding the configuration file the run reads -- `~/.config/anansi`
for the default file, or the directory of a file named by `--config FILE` or
`ANANSI_CONFIG`.  The drop-in directory is `modes/` inside it (ADR-106).  A run
with no `config.scm` uses the platform configuration directory -- `~/.config/anansi`,
or the directory named by `ANANSI_CONFIG_DIR` -- so a `modes/` directory works
without a file beside it.

The loader reads the `.scm` files in filename order and skips hidden files and
anything that is not `.scm`.  Each file is evaluated once per session in a
fresh module with `(guile)`, `(anansi api)` and `session` bound; it defines its
mode, commands, hooks and presets but is not enabled by itself.  Enable it by
name in the configuration:

```scheme
;; ~/.config/anansi/config.scm
(anansi-config (modes '(calm-links)))
```

or turn it on with its own toggle command.  A missing `modes/` directory is
silent; a file that cannot be read or raises is one finding in `*Messages*` and
the other files still load.  A failed file is tried again on the next reload,
while a file that loaded is not evaluated again.  A file that defined a mode,
command, hook or preset before it raised has those registry changes rolled
back, so fixing the file and reloading can define the same names again.

`M-x reload-config` also loads any new files in `modes/` and applies the `modes`
row to every open buffer: modes the row added are enabled, configured modes the
row dropped are disabled, and modes you turned on by hand stay on.  A name the
registry lacks or a mode callback that fails is a row in `*Messages*` and does
not stop the reload.  A failed configuration reload changes nothing and loads no
new mode file.  A loaded mode file is not re-read on reload: restart the
browser to replace one.

Mode files are trusted Scheme, not configuration: they get the whole language
and run in the core's process, and the configuration language's allow-list
sandbox does not apply to them.  Capabilities are still declarations and grants:
enabling a mode manually prompts for what it declares, while the configuration's
`modes` row records the grant without asking.  Install only files you trust.

For a mode shipped with the tree or built into a custom launcher, the internal
path is unchanged: put its module under `core/anansi/modes/`, add it to
`shipped-modes` in `core/anansi/modes.scm`, and let the program's installer
define it at start-up.  A custom launcher can also pass `make-session`'s
`#:mode-directory` its own directory, or `#f` for no drop-in directory.

For the development workflow around the tree -- formatting, tests, docs and the
gate -- read [the hacking guide](hacking.md).

# What extensions do not do yet

- **No remote code and no scriptlets.**  The policy bundle has no scriptlet
  engine and no remote rule fetch; a mode can inject a `script` rule, but the
  ad blocker deliberately reports scriptlet lines rather than running them.
- **No extension marketplace or isolation process.**  Modes share the core's
  process and capabilities are declarations plus consent, not an OS sandbox.
- **A small policy vocabulary.**  The bundle carries request matchers (literal
  path, page domains, first/third party, eight resource types) and content site
  scopes; a mode that wants a matcher outside that closed set reports the gap
  instead of pretending it ran.
- **No unpackaged plugins from a website.**  Installing an extension means a
  local file under `<config dir>/modes/` or a change to the checkout; a page
  cannot install one, and a reload loads only new filenames, not a changed
  loaded file.
