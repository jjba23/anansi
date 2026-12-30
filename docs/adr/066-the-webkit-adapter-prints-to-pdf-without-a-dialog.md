# ADR-066 — the WebKit adapter prints to PDF without a dialog

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (#34, M9-05; finishes the WebKit adapter's print row)
- Related: ADR-064 (the WebKit adapter is an in-process GTK view), ADR-058 (the
  engine's version is probed before it loads), ADR-041 (the CEF runtime is a
  pinned fetch)

## Context

the engine capability matrix's `print / PDF / screenshot` row answered
`negotiated` for WebKit since v0.43.0.  The Chromium adapter writes both:
`print_pdf` through CEF's `print_to_pdf` and a screenshot from its frame.

WebKit's adapter wrote a 24-bit BMP from `webkit_web_view_get_snapshot` and
refused a `.pdf` destination with a reason that named the print dialog:
`WebKitPrintOperation` is a thin wrapper over `GtkPrintOperation`, its
`run_dialog` is dialog-driven, and `v0.43.0`'s first look stopped there.

The refusal was a guess about the API rather than a fact about it.  The same
`WebKitPrintOperation` has a second entry point that opens no dialog: `print()`.

It runs the underlying `GtkPrintOperation` to completion, and GTK has always had
a "Print to File" backend that writes a PDF to a URI named in the print
settings.  The same operation's `finished` and `failed` signals say how it
ended.

## Options

1. **Keep the refusal and write an ADR that WebKitGTK cannot print to PDF.**  It
   would be false: the library the adapter already binds can.
2. **Drive `GtkPrintOperation` ourselves through WebKit's web-process print
   path.**

   There is no public entry point for printing a `WebKitWebView` except
   `WebKitPrintOperation`; taking the view's HTML and handing it to another
   renderer would be the host rendering the page (invariant 1) and would not be
   WebKit's own layout.
3. **Take the BMP and convert it to a PDF.**  An image wrapped in a PDF is not a
   printed page: no text, no selectable output, no pagination.

   The task forbids faking a PDF from the BMP, and so does invariant 1.
4. **Drive `WebKitPrintOperation::print()` to GTK's "Print to File" backend.**

   The settings name the printer `Print to File`, ask for the `pdf` output
   format and point `GTK_PRINT_SETTINGS_OUTPUT_URI` at a `file://` URI for the
   path; the operation's `finished` and `failed` signals and the adapter's GLib
   context pump say when it is done, and the adapter requires the file to start
   with `%PDF-`.

## Decision

**Option 4.**

- **`WebKitEngine::print_pdf(view, path)`** builds a `WebKitPrintOperation` for
  the view's `WebKitWebView`, sets a `GtkPrintSettings` with printer
  `"Print to File"`, `GTK_PRINT_SETTINGS_OUTPUT_FILE_FORMAT = "pdf"` and
  `GTK_PRINT_SETTINGS_OUTPUT_URI = file://<path>`, and calls `print()`.

  It connects `finished` and `failed` to one shared slot, pumps the default GLib
  main context until the slot is filled or `DEADLINE` passes, and then reads the
  file back: a print operation that finished but wrote nothing, or wrote
  something that does not start with `%PDF-`, is a `Refused` and not a success.
- **The host calls it exactly where it called Chromium's.**

  `Browser::save_page`'s `WebKit` arm now routes `"pdf"` to `print_pdf` and
  `"screenshot"` to `save_screenshot`, the same two calls and the same kind
  vocabulary the Chromium arm has.

  The core still chooses the kind from the path's suffix, so there is one place
  where a `.pdf` path becomes a PDF and one where it becomes a BMP.
- **The row is `yes`.**  `capabilities::answer(Section36::PrintPdfScreenshot)`
  answers `Yes`, and its evidence names both the BMP screenshot and the headless
  PDF.

  `EngineCapabilities` is unchanged: print is a control-plane row, not a
  view-seam capability, which is the same shape Chromium's row has had since the
  print writer landed.
- **The probe is the proof.**  `webkit-probe` adds one check, "a headless print
  writes a PDF": it calls `print_pdf` for a real page's view, reads the bytes
  back and requires them to begin with `%PDF-`.

  The probe now passes 24 checks.

## Consequences

- **the engine capability matrix's WebKit print row is a `yes`.**

  `anansi --capabilities` prints the evidence; `browser-save-page` with
  `kind: pdf` writes a real PDF through the launcher, the host and the core
  instead of answering capability-missing.
- **No dialog is ever opened.**  The minimized, undecorated window ADR-064
  created is enough: printing is not a snapshot and does not need the surface to
  be visible.
- **The print settings are the adapter's, not the user's.**  There is no print
  dialog and so no page size, margin or scale choice in this slice; the defaults
  GTK gives a `Print to File` operation are what a saved PDF has.

  A user-facing page setup is follow-up work, not a regression.
- **The check is the header, not the bytes.**  The adapter and the probe require
  a `%PDF-` header and a non-empty file; they do not parse the PDF.

  WebKit owns the page layout and the PDF writer, and a test that asserted their
  output byte for byte would be a test of WebKit's version rather than of this
  adapter.
- **Accessibility and request rules are untouched.**  The accessibility tree stays
  `no`, request rules stay `negotiated` (block only in this slice; ADR-068 and its
  amendment for issue #57 add allow and matchers), and the native widget in the
  chrome window is still follow-up work.

## What this does not decide

A page-setup or export UI (the dialog path is still there if the core grows a
prompt for it), printing to a real printer rather than a file, Chromium's print
row (unchanged and already `yes`), and a macOS WKWebView print path (M10).
