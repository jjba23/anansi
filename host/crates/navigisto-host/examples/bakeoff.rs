// navigisto-host -- write the M0-11 bake-off artifact.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The backend bake-off, as a program: measure both display backends and write
//! `reports/bakeoff/bakeoff.json` (README.org, Section 11, M0-11).
//!
//! The measurement itself lives in [`navigisto_host::bakeoff`] so that it is
//! unit-tested like the rest of the host; this example is the part a task runner
//! starts, and it does three things only: measure, write, and say where.
//!
//! Run it with `maak bakeoff`.  It needs no engine, no display and no network:
//! the backends are measured against the scripted double, which is what makes
//! the numbers reproducible on a machine that has no browser at all.

fn main() {
    let path = navigisto_host::bakeoff::artifact_path();
    if let Some(parent) = path.parent()
        && let Err(error) = std::fs::create_dir_all(parent)
    {
        eprintln!("bakeoff: cannot create {}: {error}", parent.display());
        std::process::exit(1);
    }

    let artifact = navigisto_host::bakeoff::measure();
    let json = match navigisto_host::bakeoff::to_json(&artifact) {
        Ok(json) => json,
        Err(error) => {
            eprintln!("bakeoff: cannot render the artifact: {error}");
            std::process::exit(1);
        }
    };
    match std::fs::write(&path, &json) {
        Ok(()) => {
            println!("{json}");
            println!("bakeoff: wrote {}", path.display());
        }
        Err(error) => {
            eprintln!("bakeoff: cannot write {}: {error}", path.display());
            std::process::exit(1);
        }
    }
}
