#!/bin/sh
# navigisto -- an Emacs-like browser whose engine is a choice, not a fact
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# The check the four distribution recipes call.  The specs are veritas's,
# and veritas is in the jointhefreeworld channel rather than in Guix
# itself; a recipe that required it would be a recipe that failed in a
# chroot it had never seen.  So a checkout without veritas says so and
# builds, which is what a distribution without the channel does.

set -eu

here=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$here"

# The clone a bridge keeps between runs is a git clone: git leaves the files
# it did not write, so a `.go' compiled by the last run can answer for source
# this one never read.  A checkout has no `.go' of its own, and the cache a run
# writes is the run's business, not the checkout's.
find ./scheme ./test -name '*.go' -type f -exec rm -f {} +
cache=$(mktemp -d)
trap 'rm -rf "$cache"' EXIT
XDG_CACHE_HOME=$cache
export XDG_CACHE_HOME

if guile -c '(exit (if (false-if-exception
                        (resolve-module (quote (veritas runner)) #:ensure #f))
                       0 1))'; then
    exec guile -L ./scheme -L ./test -c '((@ (veritas runner) run-tests))'
else
    echo "navigisto: veritas is not installed; skipping the tests" >&2
fi
