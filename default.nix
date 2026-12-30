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
#   lib/guile/3.0/site-ccache/     the same modules compiled ahead of time (M8-01)
#   share/applications/anansi.desktop, share/icons/hicolor/256x256/apps/anansi.png
#   share/metainfo/anansi.metainfo.xml   AppStream metadata for catalogs
#   share/doc/anansi/README.md, LICENSE, manual.md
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
# Both engines are compiled in.  WebKitGTK 6.0 is a system library this package
# links; Chromium's runtime is `cef.nix` -- the same pinned archive `cef.scm`
# pins (M8-06, ADR-088), fetched once by Nix and taken here as an input, with
# `CEF_PATH` naming it for the build and `ANANSI_CEF` naming it for the
# installed launcher.  The distribution's resources land beside the binaries,
# because CEF resolves its .pak files, locales and icudtl.dat from the
# executable's own directory.
#
# One thing the build does *not* do: the test suite.  `cargo test --workspace`
# starts real processes, wants a display for the window's checks and a Guile
# with guile-json on a load path the sandbox does not set up: `maak ci` is the
# gate that runs it.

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
, cef
}:

rustPlatform.buildRustPackage {
  pname = "anansi";
  version = "1.1.37";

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
    # WebKitGTK 6.0, the second engine (M9, ADR-064): a system library, so it is
    # linked rather than fetched, and `libsoup_3' is beside it because
    # `webkitgtk-6.0.pc' requires `libsoup-3.0.pc'.  The adapter that drives it
    # is compiled in by `cargoBuildFlags' below; the feature is off by default
    # and nothing the gate runs needs either package.
    webkitgtk_6_0
    libsoup_3
    guile_3_0
    guile-json
    # The derived index (M4-03): `rusqlite' links `-lsqlite3' here, exactly as it
    # does in the Guix package, so the host's two binaries need the library on
    # the link line.
    sqlite
  ];

  # Both engines: WebKit (ADR-064) and Chromium (M8-06, ADR-088).  The packaged
  # launcher is the program a person installs, and a browser that ships an
  # engine it was built without is not that; both features are off by default in
  # the workspace, so `maak ci` still builds and tests with neither.
  cargoBuildFlags = [ "--features" "anansi-host/webkit-runtime,anansi-host/cef-runtime" ];

  # `cef-dll-sys` resolves `<CEF_PATH>/<cef-version>/cef_linux_x86_64`, reads its
  # `archive.json` and links the library from there: pointed at `cef`'s store
  # path that is a hit, and the build fetches nothing (ADR-088).
  env.CEF_PATH = "${cef}";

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
             "$out/share/metainfo" \
             "$out/share/doc/anansi"

    cp -R core/anansi "$siteDir/anansi"
    install -m644 config/key-specs.scm config/budgets.scm "$siteDir/config/"
    install -m644 siblings/pins.scm "$siteDir/siblings/"
    install -m644 resources/anansi.desktop "$out/share/applications/anansi.desktop"
    # The icon is a PNG in the hicolor theme: `Icon=anansi' in the desktop entry
    # is resolved by icon lookups that expect png or svg, and the README's JPEG
    # is not a theme icon.
    install -m644 resources/anansi.png "$out/share/icons/hicolor/256x256/apps/anansi.png"
    # AppStream metadata (M8-01): a software catalog describes the browser from
    # `share/metainfo` without reading this recipe.
    install -m644 resources/anansi.metainfo.xml "$out/share/metainfo/anansi.metainfo.xml"
    install -m644 README.md LICENSE docs/manual.md "$out/share/doc/anansi/"

    # The core compiled ahead of time into the site-ccache the wrapper names in
    # GUILE_LOAD_COMPILED_PATH (M8-01): `scripts/compile-core.sh` is the rule
    # both package recipes share, and it skips the data file `config/budgets.scm`.
    bash scripts/compile-core.sh \
      "$siteDir" \
      "$out/lib/guile/3.0/site-ccache" \
      "${guile_3_0}/bin/guild" \
      "${guile-json}/share/guile/site/3.0"

    # Chromium's resources, beside the binaries: CEF resolves its .pak files,
    # icudtl.dat and the locales from the executable's own directory, and
    # `cef-dll-sys` copied them into target/release before this phase ran.  They
    # are links into `cef`'s store path rather than copies: libcef.so is 1.4 GB,
    # the binaries already name that directory in their RUNPATH (so the loader
    # reads the library from there), and a second copy would be hundreds of
    # megabytes duplicated for nothing.  `ln -sf` because `cargoInstallHook` has
    # already put some of these files in `bin/`.  The distribution's own
    # `libvulkan.so.1` and `libvk_swiftshader.so` are left out on purpose: they
    # are the one part of the runtime whose dependencies (`libgcc_s`, the loader)
    # are not in a store RUNPATH, and nothing this tree does loads them.
    for name in locales chrome_100_percent.pak chrome_200_percent.pak \
                resources.pak icudtl.dat v8_context_snapshot.bin \
                chrome-sandbox vk_swiftshader_icd.json libcef.so; do
      ln -sf "${cef}/158.0.6/cef_linux_x86_64/$name" "$out/bin/$name"
    done

    wrapProgram $out/bin/anansi \
      --set ANANSI_CORE_DIR "$siteDir/anansi" \
      --set ANANSI_GUILE "${guile_3_0}/bin/guile" \
      --set ANANSI_CEF "${cef}" \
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
