# anansi -- a browser you operate, not one you point at
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>

# The same environment manifest.scm describes, for a machine that uses Nix:
#
#   nix develop          # the build shell the tasks run in
#   nix build            # the package (`default.nix'), or `nix run .#anansi'
#   nix flake check      # the smoke check: the built launcher answers its version
#
# It carries what the tasks need to *build*: the Rust toolchain the workspace is
# written for, GTK 4 with its development files (the window and the chrome crate
# are `gtk4-rs' with the `v4_18' feature, so 4.18 or newer -- a runtime library
# alone is not enough, the build reads `gtk4.pc'), and the Guile the core runs on.
#
# WebKitGTK 6.0 and libsoup 3 are here and optional at the same time: the adapter
# that drives WebKit is behind `webkit-runtime`, which is off by default, so
# nothing the gate runs touches either of them.  They are in the shell because
# they are a distribution's library rather than a download -- `maak webkit',
# `maak webkit-probe' and `maak conformance-webkit' find them on
# `PKG_CONFIG_PATH' and nothing is fetched -- and a machine with no
# `webkitgtk-6.0.pc' is a machine where `maak conformance-webkit' prints a named
# skip.
#
# Two deliberate omissions, both the same rule as manifest.scm's:
#
# - CEF is not in the shell.  It is a pinned 340 MB runtime (ADR-041): the
#   *package* carries it as `cef.nix` (M8-06, ADR-088), while a checkout fetches
#   the same archive into its own cache with `maak cef-fetch'; putting a browser
#   in a dev shell would make `nix develop' a download nobody asked for.
# - No test suite in the package's build (M8-01).  `cargo test --workspace'
#   starts real processes and needs a display: `maak ci' is the gate, and
#   `checks' here is the smoke test of the *installed* launcher, not the suite.

{
  description = "anansi - a keyboard-driven, hackable browser where Guile Scheme stays in charge";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      supportedSystems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;

      # The pinned siblings (README.md, the roadmap, task M4-01; the sibling rules).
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
      # The package (M8-01): `default.nix`, the same tree `guix.scm` installs,
      # with the pinned CEF runtime (M8-06, ADR-088) as its own package beside
      # it -- `cef.nix`, the same distribution `cef.scm` pins.
      packages = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          anansi-cef = pkgs.callPackage ./cef.nix { };
          anansi = pkgs.callPackage ./default.nix { cef = self.packages.${system}.anansi-cef; };
          default = self.packages.${system}.anansi;
        });

      # `nix run` starts the launcher; the host and the window are its siblings in
      # the same store path, which is what the launcher looks for (ADR-043).
      apps = forAllSystems (system: {
        anansi = {
          type = "app";
          program = "${self.packages.${system}.anansi}/bin/anansi";
        };
        default = self.apps.${system}.anansi;
      });

      # The smoke test of the installed program, as a check: the packaged
      # launcher answers its version, that version is the one the tree declares,
      # the host -- which the launcher runs as a sibling -- answers its own, and
      # `anansi --engines` answers chromium available from the store it was
      # installed from (M8-06, ADR-088).  It needs no display and no network:
      # `maak nix-package' is the same four questions from the other side.
      checks = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          anansi = self.packages.${system}.anansi;
          declared = (builtins.fromTOML (builtins.readFile ./Cargo.toml)).workspace.package.version;
        in
        {
          anansi-smoke = pkgs.runCommand "anansi-smoke-${anansi.version}" { } ''
            set -eu
            version="$(${anansi}/bin/anansi --version)"
            echo "anansi --version: $version"
            case "$version" in
              *${declared}*) ;;
              *) echo "the launcher says '$version' and Cargo.toml says '${declared}'" >&2; exit 1 ;;
            esac
            host_version="$(${anansi}/bin/anansi-host --version)"
            echo "anansi-host --version: $host_version"
            case "$host_version" in
              *${declared}*) ;;
              *) echo "the host says '$host_version' and Cargo.toml says '${declared}'" >&2; exit 1 ;;
            esac
            engines="$(${anansi}/bin/anansi --engines)"
            echo "anansi --engines: $engines"
            echo "$engines" | grep -A1 '"name": "chromium"' | grep -q '"available": true' ||
              { echo "the installed launcher does not report Chromium available (ADR-088)" >&2; exit 1; }
            touch $out
          '';
        });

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
              # `libcef.so` names NSS, NSPR, CUPS, udev, ATK, AT-SPI, D-Bus
              # and ALSA among its DT_NEEDED entries, and GNU ld resolves those
              # symbols while linking the Chromium adapter.  `maak
              # build-chromium` asks pkg-config for their library directories
              # and passes them through `-rpath-link` (RUSTFLAGS), LIBRARY_PATH
              # and LD_LIBRARY_PATH, so the development shell carries them
              # (#52).
              nspr
              nss
              cups
              eudev
              at-spi2-core
              dbus
              alsa-lib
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
              # WebKitGTK 6.0's `webkitgtk-6.0.pc' requires `libsoup-3.0.pc', so
              # the two travel together for the reason `xz' is beside `gtk' in
              # manifest.scm: a shell carries a package's `.pc' files only when
              # the package is in it.  Optional: `webkit-runtime' is off by
              # default and the gate needs neither.
              webkitgtk_6_0
              libsoup_3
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
