#!/bin/sh
# navigisto -- an Emacs-like browser whose engine is a choice, not a fact
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# The host's crates, in one tarball, because a build environment has no
# registry: Guix runs cargo offline against a directory of crates, and a
# crates.io it cannot reach is a host it cannot build.
#
# The tarball is made from Cargo.lock and checked into the tree, so that a
# checkout builds with `guix build -f guix.scm'.  A commit that changes the
# crates changes this file in the same commit -- which is what --check is for,
# and why --check needs no network.
#
#   ./scripts/vendor.sh             write rust/vendor.tar.gz
#   ./scripts/vendor.sh --check     fail when it is not the crates Cargo.lock names
#   ./scripts/vendor.sh --reproduce write it again and fail when it differs

set -eu

here=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$here"

# The crates Cargo.lock takes from a registry -- the ones a vendor tree holds.
# The browser's own crates are path packages and are not vendored, so a name
# without a `source' is a crate this checkout carries rather than borrows.
locked_crates() {
    awk '
        /^name = / { name = $3 }
        /^source = .*registry/ { registry = 1 }
        /^$/ { if (registry && name != "") print name;
               name = ""; registry = 0 }
        END { if (registry && name != "") print name }
    ' Cargo.lock | tr -d '"' | sort -u
}

# A vendor directory is named for the crate, and for the crate and its version
# when one crate is here twice: `syn' and `syn-2.0.119' are one name.
vendored_crates() {
    tar tzf rust/vendor.tar.gz |
        sed -n 's|^\./\([^/][^/]*\)/$|\1|p' |
        sed 's/-[0-9][0-9.]*\(-.*\)*$//' |
        sort -u
}

check() {
    locked=$(locked_crates)
    vendored=$(vendored_crates)
    if [ "$locked" = "$vendored" ]; then
        echo "navigisto: rust/vendor.tar.gz is the crates Cargo.lock names"
        return 0
    fi
    echo "navigisto: rust/vendor.tar.gz is not the crates Cargo.lock names:" >&2
    printf '%s\n' "$locked" | while read -r crate; do
        printf '%s\n' "$vendored" | grep -qx "$crate" ||
            echo "  missing: $crate" >&2
    done
    printf '%s\n' "$vendored" | while read -r crate; do
        printf '%s\n' "$locked" | grep -qx "$crate" ||
            echo "  extra:   $crate" >&2
    done
    echo "navigisto: run ./scripts/vendor.sh" >&2
    return 1
}

write() {
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    cargo vendor --locked --manifest-path rust/Cargo.toml "$work/vendor" > /dev/null
    # Every crate Cargo.lock names is here, including the ones only Windows
    # and wasm resolve: cargo resolves the whole graph even when it builds one
    # target, and a directory source missing one is a resolution failure.  The
    # tarball is 8MB for that reason, and 8MB is what an offline build costs.
    #
    # The GNU format and not the PAX one: a PAX header records the fraction of
    # a second a file was touched at, which is the one thing about a checkout
    # that differs every time cargo writes it.  The gzip stream is written
    # without a name or a time for the same reason.
    tar --format=gnu --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
        -cf - -C "$work/vendor" . | gzip -n -9 > "$work/vendor.tar.gz"
    if [ "${1:-}" = "--reproduce" ]; then
        if cmp -s "$work/vendor.tar.gz" rust/vendor.tar.gz; then
            echo "navigisto: rust/vendor.tar.gz is up to date"
        else
            echo "navigisto: rust/vendor.tar.gz is out of date; run ./scripts/vendor.sh" >&2
            return 1
        fi
    else
        mv "$work/vendor.tar.gz" rust/vendor.tar.gz
        echo "navigisto: wrote rust/vendor.tar.gz"
    fi
}

case "${1:-}" in
    --check) check ;;
    --reproduce) write --reproduce ;;
    "") write ;;
    *) echo "usage: $0 [--check|--reproduce]" >&2; exit 2 ;;
esac
