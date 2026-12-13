// anansi-host -- the launcher's configuration flags
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The launcher's configuration flags (task M3-04) and the policy dump (M3-06).
//!
//! The file itself is Scheme, and its reader lives in the core, where the
//! key-spec table and the diagnostics live.  This module is the *decoder* the
//! launcher needs before it starts anything: it turns `--config FILE`,
//! `--check-config [FILE]`, `--print-config [FILE]`,
//! `--dump-default-config`, `--dump-policy [FILE]`, `--doctor` and `--engines`
//! into an [`Action`], rejects a misspelling with one sentence, and resolves the
//! platform's default path.  It evaluates nothing and reads no configuration: the
//! core's `main` is what does both, in the same module the session starts with.
//!
//! `--doctor` and `--engines` are the host's reports, forwarded unchanged: the
//! launcher knows where the host sits, and a person should not have to find that
//! path to ask what the machine can run (M6-03).
//!
//! `--dump-policy` is the odd one of the five: the core prints the bundle, but the
//! *launcher* decodes it before printing it (see [`crate::policy`]).  A bundle the
//! host cannot read is a bundle it could not execute, and a dump that printed one
//! would be a promise the browser cannot keep.
//!
//! The split is the same one the rest of the tree uses.  A path rule belongs to
//! `platform-linux`; a Scheme value belongs to the core; the launcher is the
//! place that knows both and starts the right process.  A decoder here is small
//! enough to test as a value, which is why the flags do not live in `main`.

use std::path::PathBuf;

use anansi_platform_linux::Paths;

/// The variable that names the configuration file the launcher resolved.
///
/// The core reads the same name.  The launcher sets it for the child instead of
/// expecting the child to guess a platform directory.
pub const CONFIG_VARIABLE: &str = "ANANSI_CONFIG";

/// The variable that asks the core for a diagnostic action instead of a session.
pub const CONFIG_ACTION_VARIABLE: &str = "ANANSI_CONFIG_ACTION";

/// The variable that names the history file a history action reads.
///
/// The core reads the same name; `--export-history FILE` and `--import-history
/// FILE` are this variable plus an action, and a session reads it as the tree it
/// navigates (M4-02).
pub const HISTORY_VARIABLE: &str = "ANANSI_HISTORY_FILE";

/// The variable that names the bookmarks file a link check reads (M4-07).
pub const CHECK_FILE_VARIABLE: &str = "ANANSI_CHECK_FILE";

/// The variable that names the file a link check writes its reading to (M4-07).
pub const CHECK_RESULTS_VARIABLE: &str = "ANANSI_CHECK_RESULTS";

/// The file name under the platform's config directory.
pub const CONFIG_FILE: &str = "config.scm";

/// What a command line asked the launcher to do.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Action {
    /// Start the browser, with an optional configuration file.
    Run(Option<PathBuf>),
    /// Report the configuration's findings; non-zero when there are any.
    Check(Option<PathBuf>),
    /// Print the effective settings.
    Print(Option<PathBuf>),
    /// Print the starter file rendered from the key-spec table.
    Dump,
    /// Print the compiled policy bundle, decoded first (M3-06).
    Policy(Option<PathBuf>),
    /// Connect to the running core's REPL (M3-07).
    Repl,
    /// Print the visit tree as its history file (M4-02).
    ExportHistory(Option<PathBuf>),
    /// Read a history file and write it to the session's own history (M4-02).
    ImportHistory(PathBuf),
    /// Print the browser's version and the sibling pins it expects (M4-01).
    Version,
    /// Print the host's platform and capability report (M6-03).
    Doctor,
    /// Print the engine report (M6-03).
    Engines,
    /// Check every link a bookmarks file holds (M4-07).  The job child.
    CheckBookmarks {
        /// The bookmarks file to read; the core derives the default when absent.
        file: Option<PathBuf>,
        /// Where the reading is written; the core derives it beside the file.
        results: Option<PathBuf>,
    },
    /// Print the usage and exit successfully.
    Help,
}

/// The usage text, one line per shape.
pub const USAGE: &str = "\
usage: anansi [--config FILE]
       anansi --check-config [FILE]
       anansi --print-config [FILE]
       anansi --dump-default-config
       anansi --dump-policy [FILE]
       anansi --export-history [FILE]
       anansi --import-history FILE
       anansi --version
       anansi --doctor
       anansi --engines
       anansi check-bookmarks [--file FILE] [--results FILE]
       anansi repl
       anansi --help

  --config FILE          read FILE instead of the platform default
  --check-config [FILE]  print configuration findings; exit non-zero on any
  --print-config [FILE]  print the effective settings
  --dump-default-config  print the starter configuration
  --dump-policy [FILE]   print the policy bundle the host executes
  --export-history [FILE]  print the visit tree in FILE (or the session's file)
  --import-history FILE    read FILE and write it as the session's history
  --version                print the core's version and the pinned siblings
  --doctor                 print the host's platform and capability report (JSON)
  --engines                print which engines this build can drive (JSON)
  check-bookmarks          check every link the bookmarks file holds (a job child)
  repl                   evaluate Scheme in the running core's REPL socket
  --help                 show this text
";

/// Parse `check-bookmarks [--file FILE] [--results FILE]`, the subcommand already
/// consumed.
///
/// Both files are optional, because a person running the check by hand names
/// neither: the core derives the bookmarks file from `ANANSI_BOOKMARKS_FILE` or
/// the XDG data directory, and writes the reading beside it.  A job passes both,
/// so the core and the child agree on one path without a temporary directory or
/// a message.
fn parse_check_bookmarks(arguments: &[String]) -> Result<Action, String> {
    let mut file = None;
    let mut results = None;
    let mut rest = arguments;
    while let Some((argument, tail)) = rest.split_first() {
        let (name, inline) = match argument.split_once('=') {
            Some((name, value)) => (name, Some(value.to_string())),
            None => (argument.as_str(), None),
        };
        if name != "--file" && name != "--results" {
            return Err(format!(
                "check-bookmarks takes --file and --results, and {name} is neither"
            ));
        }
        let value = if let Some(value) = inline {
            rest = tail;
            value
        } else {
            let (value, after) = tail
                .split_first()
                .ok_or_else(|| format!("{name} needs a file"))?;
            rest = after;
            value.clone()
        };
        if value.is_empty() {
            return Err(format!("{name}= needs a file"));
        }
        if name == "--file" {
            file = Some(PathBuf::from(value));
        } else {
            results = Some(PathBuf::from(value));
        }
    }
    Ok(Action::CheckBookmarks { file, results })
}

/// Decode a command line, without the program's own name.
///
/// `--check-config`, `--print-config` and `--dump-policy` take an optional file.
/// A following argument that begins with `-` is the next flag, not a file: a user
/// who typed `--check-config --print-config` asked for two actions, and the
/// decoder says so rather than treating the second flag as a path.
pub fn parse(arguments: &[String]) -> Result<Action, String> {
    match arguments {
        [] => Ok(Action::Run(None)),
        [flag] if flag == "--help" => Ok(Action::Help),
        [flag] if flag == "--version" => Ok(Action::Version),
        [flag] if flag == "--doctor" => Ok(Action::Doctor),
        [flag] if flag == "--engines" => Ok(Action::Engines),
        [command, rest @ ..] if command == "check-bookmarks" => parse_check_bookmarks(rest),
        [flag] if flag == "--dump-default-config" => Ok(Action::Dump),
        [flag] if flag == "--dump-policy" => Ok(Action::Policy(None)),
        [flag] if flag == "repl" => Ok(Action::Repl),
        [flag] if flag == "--check-config" => Ok(Action::Check(None)),
        [flag] if flag == "--export-history" => Ok(Action::ExportHistory(None)),
        [flag] if flag == "--import-history" => {
            Err("--import-history needs a file to read".to_string())
        }
        [flag] if flag == "--config" => Err("--config needs a file".to_string()),
        [flag] if flag == "--print-config" => Ok(Action::Print(None)),
        [flag, path] if flag == "--config" => {
            if path.starts_with('-') {
                Err(format!("--config needs a file, and {path} is another flag"))
            } else {
                Ok(Action::Run(Some(PathBuf::from(path))))
            }
        }
        [flag, path] if flag == "--dump-policy" => {
            if path.starts_with('-') {
                Err(format!(
                    "--dump-policy takes at most one file, and {path} is another flag"
                ))
            } else {
                Ok(Action::Policy(Some(PathBuf::from(path))))
            }
        }
        [flag, path] if flag == "--export-history" => {
            if path.starts_with('-') {
                Err(format!(
                    "--export-history takes at most one file, and {path} is another flag"
                ))
            } else {
                Ok(Action::ExportHistory(Some(PathBuf::from(path))))
            }
        }
        [flag, path] if flag == "--import-history" => {
            if path.starts_with('-') {
                Err(format!(
                    "--import-history needs a file to read, and {path} is another flag"
                ))
            } else {
                Ok(Action::ImportHistory(PathBuf::from(path)))
            }
        }
        [flag, path] if flag == "--check-config" => {
            if path.starts_with('-') {
                Err(format!(
                    "--check-config takes at most one file, and {path} is another flag"
                ))
            } else {
                Ok(Action::Check(Some(PathBuf::from(path))))
            }
        }
        [flag, path] if flag == "--print-config" => {
            if path.starts_with('-') {
                Err(format!(
                    "--print-config takes at most one file, and {path} is another flag"
                ))
            } else {
                Ok(Action::Print(Some(PathBuf::from(path))))
            }
        }
        [argument] if argument.starts_with("--config=") => {
            let path = &argument["--config=".len()..];
            if path.is_empty() {
                Err("--config= needs a file".to_string())
            } else {
                Ok(Action::Run(Some(PathBuf::from(path))))
            }
        }
        [argument] if argument.starts_with("--dump-policy=") => {
            let path = &argument["--dump-policy=".len()..];
            if path.is_empty() {
                Err("--dump-policy= needs a file".to_string())
            } else {
                Ok(Action::Policy(Some(PathBuf::from(path))))
            }
        }
        [argument] if argument.starts_with("--export-history=") => {
            let path = &argument["--export-history=".len()..];
            if path.is_empty() {
                Err("--export-history= needs a file".to_string())
            } else {
                Ok(Action::ExportHistory(Some(PathBuf::from(path))))
            }
        }
        [argument] if argument.starts_with("--import-history=") => {
            let path = &argument["--import-history=".len()..];
            if path.is_empty() {
                Err("--import-history= needs a file".to_string())
            } else {
                Ok(Action::ImportHistory(PathBuf::from(path)))
            }
        }
        [argument] if argument.starts_with("--check-config=") => {
            let path = &argument["--check-config=".len()..];
            if path.is_empty() {
                Err("--check-config= needs a file".to_string())
            } else {
                Ok(Action::Check(Some(PathBuf::from(path))))
            }
        }
        [argument] if argument.starts_with("--print-config=") => {
            let path = &argument["--print-config=".len()..];
            if path.is_empty() {
                Err("--print-config= needs a file".to_string())
            } else {
                Ok(Action::Print(Some(PathBuf::from(path))))
            }
        }
        [argument, ..] if argument.starts_with('-') => Err(format!("unknown option {argument}")),
        [argument] => Err(format!(
            "unexpected argument {argument}; the browser takes no URL on this command line yet"
        )),
        _ => Err("too many arguments".to_string()),
    }
}

/// The platform's default configuration file, whether or not it exists.
///
/// `None` when the platform cannot resolve a config directory at all (no
/// `HOME`, no `XDG_CONFIG_HOME`, no override): a launcher that invented one
/// would be a second answer to where a user's file lives.
pub fn default_path() -> Option<PathBuf> {
    Paths::from_env()
        .ok()
        .map(|paths| paths.config().join(CONFIG_FILE))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse_ok(arguments: &[&str]) -> Action {
        parse(
            &arguments
                .iter()
                .map(|value| (*value).to_string())
                .collect::<Vec<_>>(),
        )
        .expect("the command line should decode")
    }

    fn parse_err(arguments: &[&str]) -> String {
        parse(
            &arguments
                .iter()
                .map(|value| (*value).to_string())
                .collect::<Vec<_>>(),
        )
        .expect_err("the command line should be refused")
    }

    #[test]
    fn no_arguments_starts_the_browser() {
        assert_eq!(parse_ok(&[]), Action::Run(None));
    }

    #[test]
    fn config_takes_one_file() {
        assert_eq!(
            parse_ok(&["--config", "mine.scm"]),
            Action::Run(Some(PathBuf::from("mine.scm")))
        );
        assert_eq!(
            parse_ok(&["--config=mine.scm"]),
            Action::Run(Some(PathBuf::from("mine.scm")))
        );
    }

    #[test]
    fn diagnostics_take_an_optional_file() {
        assert_eq!(parse_ok(&["--check-config"]), Action::Check(None));
        assert_eq!(
            parse_ok(&["--check-config", "mine.scm"]),
            Action::Check(Some(PathBuf::from("mine.scm")))
        );
        assert_eq!(parse_ok(&["--print-config"]), Action::Print(None));
        assert_eq!(
            parse_ok(&["--print-config=mine.scm"]),
            Action::Print(Some(PathBuf::from("mine.scm")))
        );
        assert_eq!(parse_ok(&["--dump-default-config"]), Action::Dump);
        assert_eq!(parse_ok(&["--doctor"]), Action::Doctor);
        assert_eq!(parse_ok(&["--engines"]), Action::Engines);
        assert_eq!(parse_ok(&["--dump-policy"]), Action::Policy(None));
        assert_eq!(
            parse_ok(&["--dump-policy", "mine.scm"]),
            Action::Policy(Some(PathBuf::from("mine.scm")))
        );
        assert_eq!(
            parse_ok(&["--dump-policy=mine.scm"]),
            Action::Policy(Some(PathBuf::from("mine.scm")))
        );
        assert_eq!(parse_ok(&["--help"]), Action::Help);
    }

    #[test]
    fn a_misspelling_is_one_sentence() {
        assert!(parse_err(&["--chek-config"]).contains("unknown option --chek-config"));
        assert!(parse_err(&["--config"]).contains("--config needs a file"));
        assert!(parse_err(&["--config", "--check-config"]).contains("another flag"));
        assert!(parse_err(&["--dump-policy="]).contains("needs a file"));
        assert!(parse_err(&["--dump-policy", "--help"]).contains("another flag"));
        assert!(parse_err(&["extra.scm"]).contains("unexpected argument extra.scm"));
    }
}
