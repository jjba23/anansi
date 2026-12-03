// navigisto -- an Emacs-like browser whose engine is a choice, not a fact
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The chores that are neither the browser nor the host: building the
//! host and putting it where the browser looks for it.
//!
//! `cargo xtask install --prefix /usr` copies the host to
//! `/usr/libexec/navigisto/navigisto-host`, which is where a packaged
//! browser looks for it, and prints the path it wrote, because a build
//! chore that said nothing would be one a packaging recipe would have to
//! guess at.

use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    let arguments: Vec<String> = env::args().skip(1).collect();
    let result = match arguments.first().map(|argument| argument.as_str()) {
        Some("build") => build(),
        Some("install") => install(&arguments[1..]),
        Some("run") => run(),
        _ => {
            eprintln!("usage: cargo xtask build | install --prefix DIR | run [-- URL]");
            std::process::exit(2);
        }
    };
    if let Err(reason) = result {
        eprintln!("xtask: {}", reason);
        std::process::exit(1);
    }
}

fn build() -> Result<(), String> {
    // The host's window is GTK, so its crates come from a registry unless a
    // vendor directory is in place: a distribution that builds offline runs
    // `cargo vendor` first and passes `--offline` itself, which is a
    // decision about its own network and not one this chore can make.
    let status = Command::new("cargo")
        .args(["build", "-p", "navigisto-host"])
        .status()
        .map_err(|error| error.to_string())?;
    if status.success() {
        Ok(())
    } else {
        Err("cargo build failed".to_string())
    }
}

fn host() -> PathBuf {
    let profile = env::var("PROFILE").unwrap_or_else(|_| "debug".to_string());
    PathBuf::from("target").join(profile).join("navigisto-host")
}

fn prefix(arguments: &[String]) -> PathBuf {
    let mut prefix = PathBuf::from("/usr");
    let mut index = 0;
    while index < arguments.len() {
        if arguments[index] == "--prefix" && index + 1 < arguments.len() {
            prefix = PathBuf::from(&arguments[index + 1]);
            index += 1;
        }
        index += 1;
    }
    prefix
}

fn install(arguments: &[String]) -> Result<(), String> {
    build()?;
    let prefix = prefix(arguments);
    let directory = prefix.join("libexec").join("navigisto");
    fs::create_dir_all(&directory).map_err(|error| error.to_string())?;
    let destination = directory.join("navigisto-host");
    fs::copy(host(), &destination).map_err(|error| error.to_string())?;
    println!("{}", destination.display());
    Ok(())
}

fn run() -> Result<(), String> {
    let status = Command::new("guile")
        .args(["-L", "scheme", "-c", "((@ (navigisto main) main))"])
        .status()
        .map_err(|error| error.to_string())?;
    if status.success() {
        Ok(())
    } else {
        Err("the browser exited badly".to_string())
    }
}
