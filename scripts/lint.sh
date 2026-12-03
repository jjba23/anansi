#!/bin/sh
# navigisto -- the formatting and linting a pipeline asks for
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# `sift check' is the formatter's question and `sift lint' is the linter's;
# the Rust side asks rustfmt and clippy the same ones.  The tools come from
# the environment manifest.scm describes, at the revision channels.scm pins,
# which is the toolchain `maak fmt' uses.

set -eu

here=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$here"

find . -maxdepth 6 \( -name target -o -name reports -o -name dist -o -name .git \) -prune \
     -o -name '*.scm' -type f -print0 | xargs -0 -r sift check
find . -maxdepth 6 \( -name target -o -name reports -o -name dist -o -name .git \) -prune \
     -o -name '*.scm' -type f -print0 | xargs -0 -r sift lint --severity warning

cd rust
cargo fmt --check
cargo clippy --offline --all-targets -- -D warnings
