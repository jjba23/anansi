# anansi -- a browser you operate, not one you point at
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>

# The package of this checkout as it stands (M8-01).  `guix.scm` is the same
# program for the people who build with Guix, and the two install the same tree:
#
#   bin/anansi  bin/anansi-host  bin/anansi-window
#   share/guile/site/3.0/anansi/   the core, as `(anansi ...)' modules
#   share/guile/site/3.0/config/   the configuration vocabulary the core imports
#   share/applications/anansi.desktop, share/icons/hicolor/256x256/apps/anansi.jpeg
#   share/doc/anansi/README.org, LICENSE
#
# The launcher is wrapped for the same three reasons it is in the Guix package:
# `ANANSI_CORE_DIR' names the store's core, `ANANSI_GUILE' the store's
# interpreter, and `GUILE_LOAD_PATH' carries the site directory (so
# `(config key-specs)' resolves beside `(anansi ...)') plus guile-json's `(json)'.
#
# `version` is written here as it is written in `Cargo.toml' and `guix.scm':
# `maak release-check` refuses a release whose copies disagree, and
# `maak nix-package' compares the built `anansi --version' with that number.
#
# What the build does *not* do, both on purpose:
#
# - No CEF.  The engine is a pinned 340 MB runtime the adapter fetches into a
#   cache of its own (`maak cef-fetch`, ADR-041); a package that vendored a
#   browser would be a different program's release schedule.  WebKit is not CEF:
#   WebKitGTK 6.0 is a system library this package links, and the adapter that
#   drives it is compiled in by the `anansi-host/webkit-runtime` feature this
#   file passes to cargo.  Nothing is fetched for it and the sandbox is never
#   turned off; a machine whose store has no WebKitGTK can still build the tree
#   without the feature, and `maak ci` does.
# - No test suite.  `cargo test --workspace' starts real processes, wants a
#   display for the window's checks and a Guile with guile-json on a load path
#   the sandbox does not set up: `maak ci` is the gate that runs it.

{ lib
, rustPlatform
, pkg-config
, makeWrapper
, gtk4
, glib
, pango
, cairo
, gdk-pixbuf
, graphene
, harfbuzz
, libsysprof-capture
, libselinux
, libsepol
, webkitgtk_6_0
, libsoup_3
, guile_3_0
, guile-json
, sqlite
}:

rustPlatform.buildRustPackage {
  pname = "anansi";
  version = "0.45.0";

  src = ./.;

  cargoLock = {
    lockFile = ./Cargo.lock;
  };

  nativeBuildInputs = [
    pkg-config
    makeWrapper
  ];

  # The GTK 4 stack is what the window and the chrome crate compile against
  # (`gtk4-rs` with its `v4_18` feature, so 4.18 or newer).  The three glib
  # companions are there because `glib-2.0.pc' lists `sysprof-capture-4' and
  # `gio-2.0.pc' lists `libselinux', and nixpkgs builds glib with both features
  # without propagating their development files.
  buildInputs = [
    gtk4
    glib
    pango
    cairo
    gdk-pixbuf
    graphene
    harfbuzz
    libsysprof-capture
    libselinux
    libsepol
    # WebKitGTK 6.0, the second engine (M9, ADR-064): a system library, unlike
    # CEF, so it is linked rather than fetched, and `libsoup_3' is beside it
    # because `webkitgtk-6.0.pc' requires `libsoup-3.0.pc'.  The adapter that
    # drives it is compiled in by `cargoBuildFlags' below; the feature is off by
    # default and nothing the gate runs needs either package.
    webkitgtk_6_0
    libsoup_3
    guile_3_0
    guile-json
    # The derived index (M4-03): `rusqlite' links `-lsqlite3' here, exactly as it
    # does in the Guix package, so the host's two binaries need the library on
    # the link line.
    sqlite
  ];

  # `anansi-host` answers WebKit when the build carries the feature (ADR-064):
  # the packaged launcher is the program a person installs, and a browser that
  # ships an engine it was built without is not that.  CEF stays out (the header
  # says why), so this is the one engine the package turns on.
  cargoBuildFlags = [ "--features" "anansi-host/webkit-runtime" ];

  # The suite is `maak ci`'s job (see the header).
  doCheck = false;

  # `buildRustPackage` installs the workspace's binaries into $out/bin already;
  # this adds the core, the configuration vocabulary, the desktop entry and the
  # docs, and wraps the launcher.
  postInstall = ''
    siteDir=$out/share/guile/site/3.0

    mkdir -p "$siteDir/config" \
             "$siteDir/siblings" \
             "$out/share/applications" \
             "$out/share/icons/hicolor/256x256/apps" \
             "$out/share/doc/anansi"

    cp -R core/anansi "$siteDir/anansi"
    install -m644 config/key-specs.scm config/budgets.scm "$siteDir/config/"
    install -m644 siblings/pins.scm "$siteDir/siblings/"
    install -m644 resources/anansi.desktop "$out/share/applications/anansi.desktop"
    install -m644 resources/anansi.jpeg "$out/share/icons/hicolor/256x256/apps/anansi.jpeg"
    install -m644 README.org LICENSE "$out/share/doc/anansi/"

    wrapProgram $out/bin/anansi \
      --set ANANSI_CORE_DIR "$siteDir/anansi" \
      --set ANANSI_GUILE "${guile_3_0}/bin/guile" \
      --prefix GUILE_LOAD_PATH : "$siteDir:${guile_3_0}/share/guile/site/3.0:${guile-json}/share/guile/site/3.0" \
      --prefix GUILE_LOAD_COMPILED_PATH : "$out/lib/guile/3.0/site-ccache:${guile_3_0}/lib/guile/3.0/site-ccache:${guile-json}/lib/guile/3.0/site-ccache"
  '';

  meta = with lib; {
    description = "A keyboard-driven, hackable browser that lets a real engine render, with a Guile core";
    longDescription = ''
      anansi puts a real rendering engine behind an Emacs-shaped command loop:
      Chromium renders the page, and Guile Scheme owns everything a user can
      change -- buffers, windows, tabs, commands, keys, history, bookmarks and
      the session itself.  The core is Guile, the host and the engine adapters
      are Rust, and the two speak a JSON protocol over a socket.
    '';
    homepage = "https://github.com/jjba23/anansi";
    license = licenses.mit;
    mainProgram = "anansi";
    platforms = platforms.linux;
  };
}
