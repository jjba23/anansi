#!/bin/sh
# navigisto -- the formatting and linting a pipeline asks for
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# The first argument names the question: `check' is the formatter's,
# `lint' is the linter's, and `all' asks both.  The file list and the
# prune are one function, because a second copy of a find is a second
# list to keep in step with the first.  The tools come from the
# environment manifest.scm describes, at the revision channels.scm pins,
# which is the toolchain `maak fmt' uses.

set -eu

here=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$here"

mode=${1:-all}

scm_files() {
    find . -maxdepth 6 \( -name target -o -name reports -o -name dist \
         -o -name .git \) -prune \
         -o -name '*.scm' -type f -print0
}

check_formatting() {
    scm_files | xargs -0 -r sift check
    (cd rust && cargo fmt --check)
}

lint_warnings() {
    scm_files | xargs -0 -r sift lint --severity warning
    (cd rust && cargo clippy --offline --all-targets -- -D warnings)
}

case "$mode" in
    check) check_formatting ;;
    lint) lint_warnings ;;
    all) check_formatting; lint_warnings ;;
    *) echo "usage: $0 [check|lint|all]" >&2; exit 2 ;;
esac
