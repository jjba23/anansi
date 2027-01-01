# anansi-cef -- the pinned CEF runtime, as a package (M8-06, issue #43)
#
# SPDX-License-Identifier: MIT
# Copyright © Josep Bigorra <jjbigorra@gmail.com>

# The Nix half of `cef.scm`: one pinned CEF distribution, unpacked into the
# layout `cef-dll-sys` expects, so the anansi package can link the Chromium
# adapter and an installed browser finds its engine in the store with no cache
# and no network (ADR-088).
#
#   nix build -f cef.nix
#   nix build .#anansi-cef
#
# What the store path holds is `cef.scm`'s layout word for word:
#
#   158.0.7/cef_linux_x86_64/   the runtime, its resources, the headers, cmake/
#   share/doc/anansi-cef/       LICENSE.txt (BSD-3-Clause) and CREDITS.html
#
# `archive.json` is written by hand rather than by `cef-dll-sys`'s downloader,
# because a package build may not reach the network: the file is what the build
# script reads to refuse an engine older than the bindings.  `fetchurl` is a
# fixed-output derivation, so the 340 MB archive is fetched once by Nix and
# pinned by the hash below; the unpacked 1.5 GB distribution is a pure function
# of it.
#
# The sandbox is CEF's own default and is never turned off here or in the
# package that links this one (README.md, invariant 7), and the archive is
# Linux x86-64: a macOS or Windows distribution is M10's and M11's.

{ lib
, stdenv
, fetchurl
, bzip2
, gnutar
, patchelf
, glibc
# What `libcef.so` itself links: the browser's own stack, which the anansi
# package does not link through any `-sys` crate.  `readelf -d libcef.so` names
# these as DT_NEEDED; cairo, pango, gio, glib and gobject come with GTK 4, which
# the browser package already depends on, and the rest are listed below.
#
# They are propagated so the package that links `libcef.so` sees them at link
# time -- the linker resolves the symbols the vendor library names, and in a
# sandbox it sees only the libraries its inputs name -- and they are the rpath
# set on `libcef.so` below for run time.
, alsa-lib
, at-spi2-core
, cairo
, cups
, dbus
, eudev
, expat
, glib
, libgbm
, libx11
, libxcb
, libxcomposite
, libxdamage
, libxext
, libxfixes
, libxkbcommon
, libxrandr
, nspr
, nss
, pango
}:

let
  # The libraries `libcef.so` links, as inputs and as the rpath below: named
  # once so the two cannot drift.
  runtimeLibs = [
    alsa-lib
    at-spi2-core
    cairo
    cups
    dbus
    eudev
    expat
    glib
    libgbm
    libx11
    libxcb
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxrandr
    nspr
    nss
    pango
  ];

  version = "158.0.7";
  chromium = "158.0.8127.108";
  commit = "g8900448";
  archive = "cef_binary_${version}+${commit}+chromium-${chromium}_linux64_minimal.tar.bz2";
  top = "cef_binary_${version}+${commit}+chromium-${chromium}_linux64_minimal";
  platform = "cef_linux_x86_64";
  # The same archive `cef.scm` pins, by SHA-256 and by the SHA-1 CEF's own index
  # publishes (which is the value written into `archive.json`).
  sha1 = "8254a68ce46a6eff19c76ad964dcab5f5d50b02d";
in
stdenv.mkDerivation {
  pname = "anansi-cef";
  inherit version;

  src = fetchurl {
    url = "https://cef-builds.spotifycdn.com/${archive}";
    hash = "sha256-wwANHEBdCD7MhgeQihwhGh6gacIIoSneMtH99GI4EIU=";
  };

  nativeBuildInputs = [ bzip2 gnutar patchelf ];

  propagatedBuildInputs = runtimeLibs;

  # The archive is unpacked by the phase below, into a directory this file
  # arranges itself; nothing here is compiled, and nothing here may be stripped
  # or patched: `libcef.so` is a vendor binary and `chrome-sandbox` has to keep
  # the mode the archive gave it.  `dontUnpack` is deliberately *not* set --
  # with it on, Nix skips `unpackPhase` altogether -- and `sourceRoot` is "." so
  # the phases that remain run in the build directory the paths below are
  # relative to.
  sourceRoot = ".";
  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;
  dontPatchELF = true;
  dontPatchShebangs = true;
  dontFixup = true;

  unpackPhase = ''
    runHook preUnpack
    mkdir unpack
    tar --use-compress-program=${bzip2}/bin/bzip2 -xf $src -C unpack
    runHook postUnpack
  '';

  installPhase = ''
    runHook preInstall

    dist=$out/${version}/${platform}
    doc=$out/share/doc/anansi-cef
    mkdir -p "$dist" "$doc"

    # Release/ and Resources/ side by side, as `download-cef' arranges them:
    # the .pak files, icudtl.dat, the locales and the helper binaries live in one
    # directory, which the bindings copy next to the executable that runs them.
    for dir in Release Resources; do
      for entry in unpack/${top}/"$dir"/*; do
        mv "$entry" "$dist/"
      done
    done

    # The headers and the CMake project the bindings read, and the credits.
    for entry in CMakeLists.txt cmake include libcef_dll CREDITS.html; do
      mv "unpack/${top}/$entry" "$dist/"
    done

    # The file `cef-dll-sys` 158.0.0 refuses an old engine with: its `name` is
    # the archive, and a release older than the crate's pin is a version
    # mismatch rather than a build.
    cat > "$dist/archive.json" <<'EOF'
    {
      "type": "minimal",
      "name": "${archive}",
      "sha1": "${sha1}"
    }
    EOF

    # The licence and the credits, unsummarised.
    install -m644 unpack/${top}/LICENSE.txt "$doc/"
    install -m644 "$dist/CREDITS.html" "$doc/"

    # `libcef.so` is a vendor binary with no RUNPATH, and DT_RUNPATH on the
    # executable does not apply to the dependencies of a library it loads, so the
    # library has to name its own: every propagated library's `lib`, the GCC
    # runtime's (its NEEDED entries name `libgcc_s.so.1`), glibc's (they name
    # `ld-linux-x86-64.so.2`) and `$ORIGIN` for libvulkan.so.1 and
    # libvk_swiftshader.so beside it.
    patchelf --set-rpath \
      "${lib.makeLibraryPath runtimeLibs}:${lib.getLib stdenv.cc.cc}/lib:${glibc}/lib:\$ORIGIN" \
      "$dist/libcef.so"

    runHook postInstall
  '';

  meta = with lib; {
    description = "The pinned Chromium Embedded Framework runtime anansi ships";
    longDescription = ''
      The CEF distribution anansi's Chromium adapter is built against: the libcef
      runtime, its helper binaries and resources, the locales, and the headers and
      CMake project the bindings compile against, laid out under
      <out>/${version}/cef_linux_x86_64 exactly as cef-dll-sys expects a distribution
      to be.  A fixed-output package: the archive is pinned by SHA-256, fetched
      once by Nix, and never by the browser at run time (ADR-088).
    '';
    homepage = "https://bitbucket.org/chromiumembedded/cef";
    license = licenses.bsd3;
    platforms = [ "x86_64-linux" ];
    mainProgram = "libcef.so";
  };
}
