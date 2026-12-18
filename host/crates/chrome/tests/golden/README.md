# Chrome golden images

These PNGs are the expected pictures for the display-backed golden-image check in
`host/crates/chrome/tests/golden.rs`.  The test renders each fixed state through the
real `anansi-window` process on a private Xvfb, captures the root window, crops each
named region and compares the crop with the PNG of the same name (with the small
per-pixel tolerance in `tests/golden.rs`).  The check runs as part of
`cargo test --workspace` (`maak unit` and `maak ci`) where `Xvfb` and ImageMagick are
available.

The states pin the chrome's font in their stylesheet (family `DejaVu Sans Mono`,
size 11pt) so the window's picture does not depend on the desktop's configured GTK
UI font.  `font.txt` records Fontconfig's family and file identity for that pinned
family when the goldens were recorded.  The crop rectangles, the pixel tolerance,
the pinned font and the state builders are all in `host/crates/chrome/tests/golden.rs`
(the `CASES` table, the tolerance constants and `PINNED_FONT`).

# States and regions

| State | Regions (files) | What it shows |
| --- | --- | --- |
| `full-dark` | `full-dark-tabs.png`, `full-dark-which-key.png`, `full-dark-mode-line.png`, `full-dark-echo.png` | Browser window with three tabs (one active, one pinned, one crashed), a mode line with every span role (Mode, Url, Title, Load, Zoom, Find), a message echo row and the which-key panel, in the default dark theme |
| `full-light` | `full-light-tabs.png`, `full-light-which-key.png`, `full-light-mode-line.png`, `full-light-echo.png` | The same window in the `light` theme, with an error echoed |
| `palette` | `palette-prompt.png` | The M-x palette with ten rows and one selected row |
| `vertical-left` | `vertical-left-strip.png`, `vertical-left-mode-line.png`, `vertical-left-echo.png` | The tab strip in the vertical-left layout (`ChromeLayout::new(Interface::Browser, StripPosition::Left, 20)`); the strip crop includes the page's first columns so the strip is visibly to the left of the page |

# Regenerating

After a deliberate visual change, rewrite the PNGs and `font.txt` in one command:

```sh
ANANSI_UPDATE_GOLDEN=1 cargo test --locked -p anansi-chrome --test golden
```

Review the image diff before committing.  Without `ANANSI_UPDATE_GOLDEN=1` the test
only compares; a failure names the state, the region, how many pixels differ and the
coordinates and colours of the first differing pixel.

If `Xvfb` is not on `PATH`, name it with `ANANSI_XVFB`/path/to/Xvfb= (as the other
windowed tests do).  On a machine with no `Xvfb` or no ImageMagick the test prints a
named skip and succeeds.  If the pinned font resolves to a different family or font
file than `font.txt` records and a region does not match, the test also prints a named
skip (naming both identities) instead of failing, because glyph metrics and
anti-aliasing are machine-specific; regenerate on that machine to compare against its
own rendering.
