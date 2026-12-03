#!/bin/sh
# navigisto -- an Emacs-like browser whose engine is a choice, not a fact
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# The installer the four packaging recipes call, so that what a
# distribution installs is one plan rather than four that drifted apart.
#
# The host is installed only when it has been built, because a person who
# installed the browser from a checkout without cargo has a browser that
# draws files and WebKit pages and no Chrome pages, which is a browser
# rather than an error.

set -eu

prefix=/usr

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) prefix=$2; shift 2 ;;
        --prefix=*) prefix=${1#--prefix=}; shift ;;
        *) echo "navigisto: no option $1" >&2; exit 2 ;;
    esac
done

here=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)

install -d "$prefix/bin"
install -m 0755 "$here/bin/navigisto" "$prefix/bin/navigisto"
install -d "$prefix/share/navigisto"
cp -r "$here/scheme" "$prefix/share/navigisto/scheme"
install -d "$prefix/share/man/man1"
install -m 0644 "$here/doc/navigisto.1" "$prefix/share/man/man1/navigisto.1"
install -d "$prefix/share/applications"
install -m 0644 "$here/navigisto.desktop" \
    "$prefix/share/applications/navigisto.desktop"
install -d "$prefix/share/metainfo"
install -m 0644 "$here/navigisto.metainfo.xml" \
    "$prefix/share/metainfo/navigisto.metainfo.xml"

for host in "$here/target/release/navigisto-host" \
            "$here/target/debug/navigisto-host"; do
    if [ -x "$host" ]; then
        install -d "$prefix/libexec/navigisto"
        install -m 0755 "$host" "$prefix/libexec/navigisto/navigisto-host"
        break
    fi
done

sed -i "s|@prefix@|$prefix|g" "$prefix/bin/navigisto"

echo "Installed navigisto under $prefix"
