#!/usr/bin/env bash
# anansi -- compile the Guile core ahead of time for a packaged install (M8-01).
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# A packaged anansi installs the core's Scheme sources under Guile's site
# directory and points GUILE_LOAD_COMPILED_PATH at $out/lib/guile/3.0/site-ccache.
# Without `.go' files there, every start reads and expands the sources again and
# pays the compiler's latency; with them, Guile loads the compiled modules and
# keeps the sources for `--version' and for a module the cache does not cover.
#
# Usage:
#   scripts/compile-core.sh SITE CCACHE GUILD [JSON_SITE]
#
#   SITE       the installed site directory that holds `anansi/', `config/' and
#              `siblings/' (share/guile/site/3.0 in both package recipes)
#   CCACHE     the compiled-file directory to write into
#              (lib/guile/3.0/site-ccache in both package recipes)
#   GUILD      the guild program of the Guile that will load the core; its
#              sibling `guile' runs one compiler process for the whole tree
#   JSON_SITE  the site directory of guile-json, when `(json)' is not in SITE
#
# Only a file that opens a `define-module' form is a module with a compiled
# counterpart: `config/budgets.scm' is data, read as a datum by the budget gate,
# and compiling it would be a syntax error.  The filter is the file's own text
# rather than a list of exclusions, so a new data file is skipped and a new
# module is compiled without editing this script.
#
# The compilation runs in one Guile process rather than one `guild compile' per
# module: each start would pay the interpreter's start-up and re-load every
# dependency the previous module compiled, which for this tree is minutes of
# package-build time for a result that does not depend on it.
#
# Both package recipes call this script, rather than each carrying its own copy
# of the loop: one compile rule, one place to fix it.

set -eu

site="${1:-}"
ccache="${2:-}"
guild="${3:-}"
json_site="${4:-}"

if [ -z "$site" ] || [ -z "$ccache" ] || [ -z "$guild" ]; then
  echo "usage: scripts/compile-core.sh SITE CCACHE GUILD [JSON_SITE]" >&2
  exit 2
fi

guile="$(dirname "$guild")/guile"
if [ ! -x "$guile" ]; then
  echo "anansi: no guile beside $guild, so the core cannot be compiled" >&2
  exit 1
fi

mkdir -p "$ccache"
pairs="$(mktemp)"
trap 'rm -f "$pairs"' EXIT

while IFS= read -r source; do
  if ! grep -q -F '(define-module' "$source"; then
    continue
  fi
  relative="${source#"$site"/}"
  target="$ccache/${relative%.scm}.go"
  mkdir -p "$(dirname "$target")"
  printf '%s\n%s\n' "$source" "$target" >> "$pairs"
done < <(find "$site" -type f -name '*.scm' | sort)

if [ -n "$json_site" ]; then
  "$guile" -L "$site" -L "$json_site" -c '
    (use-modules (ice-9 rdelim) (ice-9 format) (system base compile))
    (let loop ((compiled 0))
      (let ((source (read-line)) (target (read-line)))
        (cond
          ((or (eof-object? source) (eof-object? target))
           (format #t "anansi: compiled ~a Guile modules into ~a~%"
                   compiled (list-ref (command-line) 1)))
          (else
           (compile-file source #:output-file target)
           (loop (+ compiled 1))))))' "$ccache" < "$pairs"
else
  "$guile" -L "$site" -c '
    (use-modules (ice-9 rdelim) (ice-9 format) (system base compile))
    (let loop ((compiled 0))
      (let ((source (read-line)) (target (read-line)))
        (cond
          ((or (eof-object? source) (eof-object? target))
           (format #t "anansi: compiled ~a Guile modules into ~a~%"
                   compiled (list-ref (command-line) 1)))
          (else
           (compile-file source #:output-file target)
           (loop (+ compiled 1))))))' "$ccache" < "$pairs"
fi
