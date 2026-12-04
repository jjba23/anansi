// navigisto-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

// Find libguile the way the rest of the system does: through pkg-config.
//
// A checkout on Guix, Nix, Debian, Fedora or a local source build puts
// `guile-3.0.pc` in a different place every time, so the one thing this script
// must not do is name a path (README.org, Section 16: no hard-coded Linux
// paths).  pkg-config answers with the include directory and the link line,
// and `pkg_config::probe` turns that answer into `cargo:rustc-link-lib` and
// `cargo:rustc-link-search` itself.
//
// What is left for this file is the failure: a build that quietly links nothing
// fails later, at the first `scm_init_guile`, as an undefined symbol -- far
// from the cause and with no hint about what to install.  So the lookup either
// produces a link line or stops the build here with instructions.

fn main() {
    println!("cargo:rerun-if-changed=build.rs");

    // pkg-config reads the environment to decide where `.pc` files live, so a
    // changed `PKG_CONFIG_PATH` is a changed answer and the crate relinks.
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_PATH");
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_LIBDIR");
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_SYSROOT_DIR");

    // `atleast_version` is deliberate: Guile 2 lacks `scm_to_utf8_stringn`'s
    // guarantees and the C API this crate declares, and a silently older
    // interpreter would be a link error or, worse, a wrong answer.
    match pkg_config::Config::new()
        .atleast_version("3.0")
        .probe("guile-3.0")
    {
        Ok(library) => {
            // Hand the version to the crate so `navigisto_guile_safe::GUILE_VERSION`
            // can report which interpreter this build was compiled against: the
            // ABI is pinned to that copy, and a bug report that does not name it
            // cannot be checked.  This is a compile-time constant, not a warning,
            // because a successful build has nothing to complain about.
            println!(
                "cargo:rustc-env=NAVIGISTO_GUILE_VERSION={}",
                library.version
            );
        }
        Err(error) => panic!(
            "\n\
             navigisto-guile-safe cannot find the Guile 3 development files.\n\
             \n\
             This crate is navigisto's audited boundary to libguile, so it needs the Guile 3\n\
             headers and its shared library, found through pkg-config as `guile-3.0`.\n\
             \n\
             pkg-config answered: {error}\n\
             \n\
             Check the lookup by hand:\n\
             \x20 pkg-config --modversion guile-3.0\n\
             \x20 pkg-config --cflags --libs guile-3.0\n\
             \n\
             If Guile 3 is installed somewhere pkg-config does not look, point it there:\n\
             \x20 export PKG_CONFIG_PATH=/path/to/lib/pkgconfig\n\
             \n\
             The package that provides it: `guile' on Guix, `guile-3.0-dev' on Debian and\n\
             Ubuntu, `guile30-devel' on Fedora, `guile' on Arch.\n"
        ),
    }
}
