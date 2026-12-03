# navigisto -- an Emacs-like browser whose engine is a choice, not a fact
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>
#
# The Nix equivalent of manifest.scm: the same three programs, so that a
# person on NixOS runs the same `cargo build' and the same `guile' as a
# person on Guix, and the tests read the same specs.

{ pkgs ? import <nixpkgs> { } }:

pkgs.mkShell {
  name = "navigisto";

  packages = with pkgs; [
    guile
    rustc
    cargo
    git
    gtk4
    pango
    cairo
    pkg-config
  ];

  shellHook = ''
    echo "navigisto: guile -L ./scheme -L ./test -c '((@ (veritas runner) run-tests))'"
  '';
}
