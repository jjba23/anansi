# anansi -- a browser you operate, not one you point at
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>

# The same environment manifest.scm describes, for a machine that uses Nix:
#
#   nix develop
#
# It carries what the tasks need to *build*: the Rust toolchain the workspace is
# written for, GTK 4 with its development files (the window and the chrome crate
# are `gtk4-rs' with the `v4_18' feature, so 4.18 or newer -- a runtime library
# alone is not enough, the build reads `gtk4.pc'), and the Guile the core runs on.
#
# Two deliberate omissions, both the same rule as manifest.scm's:
#
# - CEF is not here.  It is a pinned 340 MB runtime the `cef' crates fetch into a
#   cache root of their own (ADR-041), and `maak cef-fetch' fills it; putting a
#   browser in a dev shell would make `nix develop' a download nobody asked for.
# - No `packages' output.  Installing anansi -- the launcher beside the host
#   and the window, the core on a load path, a desktop file -- is M8-01's
#   decision, and this flake does not guess at it.  `guix.scm' carries the same
#   project as a package for the people who build with Guix.

{
  description = "anansi - a keyboard-driven, hackable browser where Guile Scheme stays in charge";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;

      # The pinned siblings (README.org, Section 11, task M4-01; Section 18).
      # `lenkesamler' and `araneola' are consumed from a checkout at these tags,
      # never vendored; `siblings/pins.scm' is the truth and `maak siblings'
      # compares this file, `manifest.scm' and `guix.scm' against it.  The
      # checkouts themselves are `maak siblings-fetch', not a flake input: a dev
      # shell should not download two more repositories to build the host.
      siblingPins = {
        lenkesamler = "v0.2.7";
        araneola = "v0.2.20";
      };
    in
    {
      devShells = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            # `gtk4' in `buildInputs' is what puts its `dev' output -- and the
            # `gtk4.pc' the build actually reads -- on `PKG_CONFIG_PATH';
            # `pkg-config' itself is a native input, as it is in the Guix shell.
            nativeBuildInputs = with pkgs; [
              pkg-config
              cargo
              rustc
              clippy
              rustfmt
              rust-analyzer
            ];
            buildInputs = with pkgs; [
              gtk4
              glib
              pango
              gdk-pixbuf
              cairo
              graphene
              harfbuzz
              # glib's `glib-2.0.pc' lists `sysprof-capture-4' and `gio-2.0.pc'
              # lists `libselinux' as requirements, and nixpkgs builds glib with
              # both features without propagating their development files into a
              # shell; `libselinux' itself then requires `libsepol'.  Without
              # them, every `-sys' crate that asks pkg-config for
              # `--cflags --libs' fails with one of those sentences -- glib's
              # packaging, not a missing GTK.
              libsysprof-capture
              libselinux
              libsepol
              guile_3_0
              guile-json
              socat
              coreutils
              findutils
              git
              gnugrep
            ];
            shellHook = ''
              # The sibling pins, printed so a shell knows what the core expects
              # and `maak siblings' has something to disagree with.
              echo "anansi siblings: lenkesamler ${siblingPins.lenkesamler}, araneola ${siblingPins.araneola}"
              # The editor's language server wants the standard library's
              # sources; Guix wraps its `rust-analyzer' with this, Nix does not.
              export RUST_SRC_PATH=${pkgs.rustPlatform.rustLibSrc}
              # Cheap answer to "why does the window not build here?".
              pkg-config --atleast-version=4.18 gtk4 ||
                echo "anansi: GTK 4.18 or newer is required, and gtk4.pc here says $(pkg-config --modversion gtk4 2>/dev/null || echo none)" >&2
            '';
            # A Nix glibc carries no locales of its own, and `sift' is a Guile
            # program: without an archive it warns that it cannot install
            # `C.UTF-8' and reads this tree's non-ASCII Scheme as bytes, which
            # makes `maak fmt-check' report a test it would then mangle.  The
            # Guix shell has the locales; this is the equivalent here.
            LOCALE_ARCHIVE = "${pkgs.glibcLocales}/lib/locale/locale-archive";
          };
        });
    };
}
