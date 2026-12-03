#!/bin/sh
# navigisto -- an Emacs-like browser whose engine is a choice, not a fact
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# A release is the tests, then the tag: a release that tagged a tree the
# tests did not pass would be a tag nobody could use.

set -eu

here=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$here"

version=$(guile -L ./scheme -c '((@ (navigisto version) print-version))' 2>/dev/null ||
          guile -L ./scheme -c '(display (module-ref (resolve-module (quote (navigisto version))) (quote navigisto-version)))')
version=$(printf '%s' "$version" | tr -d '\n')

./scripts/install.sh --prefix /tmp/navigisto-release-check >/dev/null

guile -L ./scheme -L ./test -c '((@ (veritas runner) run-tests))'

git tag -a "v$version" -m "navigisto $version"
git push origin "v$version"
