# ADR-099 — a download's name and directory stay the host's

- Status: accepted
- Date: 2026-12-28
- Milestone: #51 (the host's remaining tables) and M4-09 (the download table)
- Related: ADR-041 (the CEF distribution), ADR-046 (the state pipe never
  waits), ADR-090 (the demo film and the engine's downloads), ADR-095 (the host
  keeps no table of its own)

## Context

`anansi-host` chooses a download's directory (`download_directory`: the
`ANANSI_DOWNLOAD_DIR` override, then `XDG_DOWNLOAD_DIR`, then `$HOME/Downloads`)
and rewrites the page's suggested file name into a safe one (`safe_file_name`:
path separators and control characters removed, a length bound, device names
guarded, a hidden file's leading dot stripped, a unique suffix added for a
collision).

The issue that preceded ADR-095 asked whether a mode routing downloads by type
or site should make that decision in Scheme: the host would ask the core as a
download begins -- a `download.begin` method carrying the suggested name, the
URL and the MIME type, answered by the core with the name and directory to use.

That would be a new request in front of a file the engine is already streaming.

## Decision

**The download's file name and directory stay the host's; no `download.begin`
method is added in this version.**

The reasons are three, and they are the frame loop's, the platform's and the
already-core rule:

- **The destination is chosen inside the engine's callback.**

  CEF's `DownloadHandler::GetPathForDownload` and WebKit's `decide-destination`
  must answer synchronously, while the response bytes are waiting; there is no
  "later" the engine can be asked to resume.

  A core request from that callback would block the engine's thread on the IPC
  pipe, which is the shape ADR-046 and invariant 2 refuse: a slow or dead core
  would stall or fail a download that the engine is already streaming.
- **The rewrite is a filesystem fact, not browser policy.**

  Path traversal, separator and control characters, length limits, reserved
  device names and collision suffixes are rules about the host's filesystem and
  the engine's suggested text; the host is the side that can see both safely.

  The directory is the platform's download location, overridden by the
  environment.
- **The user-facing rule that is a table is already the core's.**

  The unsafe-extension list travels in the policy bundle's `downloads` section
  (ADR-095), compiled from `(anansi download)`; the download's commands
  (`downloads`, `download-cancel`, `download-open`, `download-reveal`) are the
  core's; the host's download table executes the list the core sends.

A mode that routes downloads by site or type is a future feature, and it needs a
different shape than a blocking `download.begin`: either an engine adapter that
can defer destination selection or a download that starts into a staging file
and is moved after the core answers.

That design is its own ADR if it is ever asked for; it is not a round trip
bolted in front of a streaming file.

## Alternatives

- **`download.begin` answered by the core before the engine writes.**  The
  engine's callback is synchronous; blocking it on the core is the mistake
  described above.
- **The host asks the core after the engine chose, and renames.**

  It would decide nothing (the file has already started) and would add a second
  name the download knows: the page's suggestion, the engine's path and the
  core's later name could disagree for a running row.
- **A core-owned directory config row only.**  The directory is the platform's
  download fact and the environment already overrides it; a second setting would
  be a second answer to where a download goes.

  The unsafe-extension list is the table that needed the core, and it already
  travels in the bundle.
- **Letting the page's suggested name be used as given.**  Path traversal and
  device names are exactly what `safe_file_name` refuses; the host's rewrite is
  a safety rule and stays.

## Consequences

The host keeps the name and directory, and ADR-095's update names them with this
reason beside the frame loop's, the platform's and the transport's facts.

The `download.progress` and `download.finished` shapes do not move, no request
is added to the protocol, and a download never waits on the core while the
engine is writing it.  A future routing design has a named starting point rather
than a method that would have been wrong.
