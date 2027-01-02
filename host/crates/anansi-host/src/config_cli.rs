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
//! the tier's platform crate, reached through [`crate::platform`] and the
//! `Platform` trait; a Scheme value belongs to the core; the launcher is the
//! place that knows both and starts the right process.  A decoder here is small
//! enough to test as a value, which is why the flags do not live in `main`.

use std::path::PathBuf;

use crate::platform::platform;
use anansi_platform::Platform as _;

/// The variable that names the configuration file the launcher resolved.
///
/// The core reads the same name.  The launcher sets it for the child instead of
/// expecting the child to guess a platform directory.
pub const CONFIG_VARIABLE: &str = "ANANSI_CONFIG";

/// The variable that names the configuration directory the launcher resolved.
///
/// User mode files live in `modes/` inside this directory (ADR-106).  A run with a
/// configuration file uses the file's directory; a run without one still has the
/// platform's configuration directory, so a `modes/` directory works without a
/// `config.scm` beside it.
pub const CONFIG_DIR_VARIABLE: &str = "ANANSI_CONFIG_DIR";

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

/// The variable that carries the newline-separated filter-list source rows a
/// `fetch-list` job reads (issue #60).
pub const FETCH_LIST_SOURCES_VARIABLE: &str = "ANANSI_FETCH_LIST_SOURCES";

/// The variable that names a `fetch-list` job's per-URL timeout in seconds.
pub const FETCH_LIST_TIMEOUT_VARIABLE: &str = "ANANSI_FETCH_LIST_TIMEOUT";

/// The variable that names a `fetch-list` job's response size cap in bytes.
pub const FETCH_LIST_MAX_BYTES_VARIABLE: &str = "ANANSI_FETCH_LIST_MAX_BYTES";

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
    /// Print the engine capability matrix (M6-01).
    Capabilities,
    /// Crawl one site into an outline and a sitemap (M6-06).  The job child.
    Crawl {
        /// The seed URL the walk starts from.
        url: String,
        /// Where the outline is written; the core derives the XDG path when absent.
        outline: Option<PathBuf>,
        /// Where the sitemap is written; the core derives it beside the outline.
        sitemap: Option<PathBuf>,
        /// Do not write a sitemap at all.
        no_sitemap: bool,
        /// The most pages to attempt.
        max_urls: Option<u32>,
        /// How far links are followed; zero crawls only the seed.
        max_depth: Option<u32>,
        /// The pause between requests, in seconds, as the caller typed it.
        delay: Option<String>,
        /// Regular expressions a URL must match to be followed.
        include: Vec<String>,
        /// Regular expressions that keep a URL and its subtree out.
        exclude: Vec<String>,
        /// Follow links below the seed's host as well.
        subdomains: bool,
        /// Ask robots.txt before each page (the default).
        robots: bool,
        /// Read robots.txt for the site's sitemap and offer its URLs instead of
        /// walking, falling back to the bounded crawl when there is none (M6-07).
        sitemap_first: bool,
    },
    /// Check every link a bookmarks file holds (M4-07).  The job child.
    CheckBookmarks {
        /// The bookmarks file to read; the core derives the default when absent.
        file: Option<PathBuf>,
        /// Where the reading is written; the core derives it beside the file.
        results: Option<PathBuf>,
    },
    /// Download filter lists to their local files (issue #60).  The job child.
    FetchList {
        /// One or more `"URL = PATH"` source rows.
        sources: Vec<String>,
        /// The seconds one request may take, when the caller names one.
        timeout: Option<u32>,
        /// The largest response body, in bytes, when the caller names one.
        max_bytes: Option<u32>,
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
       anansi --capabilities
       anansi check-bookmarks [--file FILE] [--results FILE]
       anansi fetch-list --source \"URL = PATH\" [--source \"URL = PATH\"]
                         [--timeout SECONDS] [--max-bytes BYTES]
       anansi crawl URL [--outline FILE] [--sitemap FILE] [--max-urls N]
                        [--max-depth N] [--delay SECONDS] [--include PATTERN]
                        [--exclude PATTERN] [--subdomains] [--no-robots]
                        [--no-sitemap] [--sitemap-first]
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
  --capabilities           print the engine capability matrix (JSON)
  check-bookmarks          check every link the bookmarks file holds (a job child)
  fetch-list               download configured filter lists to local files (a job child)
  --source \"URL = PATH\"    a filter-list URL and the file it writes; repeatable
  --timeout SECONDS        per-URL request timeout (default 30)
  --max-bytes BYTES        refuse a list larger than this many bytes (default 5242880)
  crawl                    crawl one site into an outline and a sitemap (a job child)
  --sitemap-first          read robots.txt for the site's sitemap and offer its
                           URLs without crawling; fall back to the bounded crawl
                           when there is no sitemap
  repl                   evaluate Scheme in the running core's REPL socket
  --help                 show this text
";

/// The value of `--name VALUE` or `--name=VALUE`, and the index after it.
///
/// A separate value that begins with `-` is the next flag, not a value: a person
/// who typed `--outline --sitemap` asked for two things and left the first empty,
/// and the sentence says which one.
fn option_value(
    name: &str,
    inline: Option<&str>,
    arguments: &[String],
    index: usize,
) -> Result<(String, usize), String> {
    match inline {
        Some("") => Err(format!("{name}= needs a value")),
        Some(value) => Ok((value.to_string(), index + 1)),
        None => match arguments.get(index + 1) {
            Some(value) if !value.starts_with('-') => Ok((value.clone(), index + 2)),
            _ => Err(format!("{name} needs a value")),
        },
    }
}

/// Parse `crawl`, the subcommand already consumed.
///
/// A URL is the one positional argument, because `anansi crawl https://example.org/`
/// is what the manual shows; `--url` is the same value for a caller that builds a
/// command line and already has a flag.  Every bound is optional: the core's
/// defaults are one thousand pages, no depth limit and no pause beyond robots.txt.
/// `--sitemap-first` is a switch, not a bound: it changes where the URLs come from
/// (robots.txt's sitemap first, the walk second) rather than how far the walk goes.
fn parse_crawl(arguments: &[String]) -> Result<Action, String> {
    let mut url = None;
    let mut outline = None;
    let mut sitemap = None;
    let mut no_sitemap = false;
    let mut max_urls = None;
    let mut max_depth = None;
    let mut delay = None;
    let mut include = Vec::new();
    let mut exclude = Vec::new();
    let mut subdomains = false;
    let mut robots = true;
    let mut sitemap_first = false;
    let mut index = 0;
    while index < arguments.len() {
        let argument = &arguments[index];
        // A URL may contain `=`, so only a long flag is split at its first one.
        let (name, inline) = if argument.starts_with("--") {
            match argument.split_once('=') {
                Some((name, value)) => (name, Some(value)),
                None => (argument.as_str(), None),
            }
        } else {
            (argument.as_str(), None)
        };
        match name {
            "--url" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                url = Some(value);
                index = next;
            }
            "--outline" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                outline = Some(PathBuf::from(value));
                index = next;
            }
            "--sitemap" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                sitemap = Some(PathBuf::from(value));
                index = next;
            }
            "--max-urls" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                let pages = value.parse::<u32>().map_err(|_| {
                    format!("--max-urls takes a whole number of pages, not {value}")
                })?;
                if pages == 0 {
                    return Err("--max-urls takes at least one page".to_string());
                }
                max_urls = Some(pages);
                index = next;
            }
            "--max-depth" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                max_depth = Some(value.parse::<u32>().map_err(|_| {
                    format!("--max-depth takes a whole number of links, not {value}")
                })?);
                index = next;
            }
            "--delay" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                let seconds = value
                    .parse::<f64>()
                    .map_err(|_| format!("--delay takes a number of seconds, not {value}"))?;
                if !seconds.is_finite() || seconds < 0.0 {
                    return Err(format!(
                        "--delay takes a non-negative number of seconds, not {value}"
                    ));
                }
                delay = Some(value);
                index = next;
            }
            "--include" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                include.push(value);
                index = next;
            }
            "--exclude" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                exclude.push(value);
                index = next;
            }
            "--no-sitemap" | "--subdomains" | "--no-robots" | "--sitemap-first" => {
                if inline.is_some() {
                    return Err(format!("{name} takes no value"));
                }
                match name {
                    "--no-sitemap" => no_sitemap = true,
                    "--subdomains" => subdomains = true,
                    "--sitemap-first" => sitemap_first = true,
                    _ => robots = false,
                }
                index += 1;
            }
            _ if !name.starts_with('-') && url.is_none() => {
                url = Some(argument.clone());
                index += 1;
            }
            _ if name.starts_with('-') => return Err(format!("unknown option {name}")),
            _ => return Err(format!("crawl takes one URL, and {argument} is a second")),
        }
    }
    let url = url.ok_or_else(|| "crawl needs a URL to start from".to_string())?;
    if no_sitemap && sitemap.is_some() {
        return Err("--sitemap and --no-sitemap cannot both be given".to_string());
    }
    Ok(Action::Crawl {
        url,
        outline,
        sitemap,
        no_sitemap,
        max_urls,
        max_depth,
        delay,
        include,
        exclude,
        subdomains,
        robots,
        sitemap_first,
    })
}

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

/// Parse `fetch-list --source "URL = PATH" [--source ...] [--timeout SECONDS]
/// [--max-bytes BYTES]`, the subcommand already consumed (issue #60).
///
/// At least one source row is required because this child downloads only what
/// the caller names; the mode reads `adblock-sources` and hands every row over.
/// The two bounds are optional and travel only when a caller names one, so the
/// core's key-spec defaults remain the single home of theirs.
fn parse_fetch_list(arguments: &[String]) -> Result<Action, String> {
    let mut sources = Vec::new();
    let mut timeout = None;
    let mut max_bytes = None;
    let mut index = 0;
    while index < arguments.len() {
        let argument = &arguments[index];
        let (name, inline) = if argument.starts_with("--") {
            match argument.split_once('=') {
                Some((name, value)) => (name, Some(value)),
                None => (argument.as_str(), None),
            }
        } else {
            (argument.as_str(), None)
        };
        match name {
            "--source" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                if value.trim().is_empty() {
                    return Err("--source needs a \"URL = PATH\" row".to_string());
                }
                sources.push(value);
                index = next;
            }
            "--timeout" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                let seconds = value.parse::<u32>().map_err(|_| {
                    format!("--timeout takes a whole number of seconds, not {value}")
                })?;
                if seconds == 0 {
                    return Err("--timeout takes at least one second".to_string());
                }
                timeout = Some(seconds);
                index = next;
            }
            "--max-bytes" => {
                let (value, next) = option_value(name, inline, arguments, index)?;
                let bytes = value.parse::<u32>().map_err(|_| {
                    format!("--max-bytes takes a whole number of bytes, not {value}")
                })?;
                if bytes == 0 {
                    return Err("--max-bytes takes at least one byte".to_string());
                }
                max_bytes = Some(bytes);
                index = next;
            }
            _ if name.starts_with('-') => return Err(format!("unknown option {name}")),
            _ => {
                return Err(format!(
                    "fetch-list takes --source and its bounds, and {argument} is neither"
                ));
            }
        }
    }
    if sources.is_empty() {
        return Err("fetch-list needs at least one --source \"URL = PATH\"".to_string());
    }
    Ok(Action::FetchList {
        sources,
        timeout,
        max_bytes,
    })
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
        [flag] if flag == "--capabilities" => Ok(Action::Capabilities),
        [command, rest @ ..] if command == "check-bookmarks" => parse_check_bookmarks(rest),
        [command, rest @ ..] if command == "fetch-list" => parse_fetch_list(rest),
        [command, rest @ ..] if command == "crawl" => parse_crawl(rest),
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

/// The platform's configuration directory, whether or not it exists.
///
/// `None` when the platform cannot resolve a config directory at all (no
/// `HOME`, no `XDG_CONFIG_HOME`, no override): a launcher that invented one
/// would be a second answer to where a user's file lives.
pub fn default_dir() -> Option<PathBuf> {
    platform()
        .paths()
        .ok()
        .map(|paths| paths.config().to_path_buf())
}

/// The platform's default configuration file, whether or not it exists.
///
/// `None` when the platform cannot resolve a config directory at all (no
/// `HOME`, no `XDG_CONFIG_HOME`, no override): a launcher that invented one
/// would be a second answer to where a user's file lives.
pub fn default_path() -> Option<PathBuf> {
    default_dir().map(|directory| directory.join(CONFIG_FILE))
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
        assert_eq!(parse_ok(&["--capabilities"]), Action::Capabilities);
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
    fn crawl_takes_a_url_and_its_bounds() {
        assert_eq!(
            parse_ok(&["crawl", "https://example.org/"]),
            Action::Crawl {
                url: "https://example.org/".to_string(),
                outline: None,
                sitemap: None,
                no_sitemap: false,
                max_urls: None,
                max_depth: None,
                delay: None,
                include: Vec::new(),
                exclude: Vec::new(),
                subdomains: false,
                robots: true,
                sitemap_first: false,
            }
        );
        assert_eq!(
            parse_ok(&[
                "crawl",
                "--url=https://example.org/",
                "--outline",
                "out.scm",
                "--sitemap=out.xml",
                "--max-urls",
                "20",
                "--max-depth=3",
                "--delay",
                "0.25",
                "--include",
                "/docs",
                "--exclude=/private",
                "--subdomains",
                "--no-robots",
            ]),
            Action::Crawl {
                url: "https://example.org/".to_string(),
                outline: Some(PathBuf::from("out.scm")),
                sitemap: Some(PathBuf::from("out.xml")),
                no_sitemap: false,
                max_urls: Some(20),
                max_depth: Some(3),
                delay: Some("0.25".to_string()),
                include: vec!["/docs".to_string()],
                exclude: vec!["/private".to_string()],
                subdomains: true,
                robots: false,
                sitemap_first: false,
            }
        );
        assert_eq!(
            parse_ok(&["crawl", "--no-sitemap", "https://example.org/"]),
            Action::Crawl {
                url: "https://example.org/".to_string(),
                outline: None,
                sitemap: None,
                no_sitemap: true,
                max_urls: None,
                max_depth: None,
                delay: None,
                include: Vec::new(),
                exclude: Vec::new(),
                subdomains: false,
                robots: true,
                sitemap_first: false,
            }
        );
    }

    #[test]
    fn crawl_can_read_the_sitemap_before_it_walks() {
        // The flag on its own, then beside the bounds it is meant to replace: a
        // crawl that asked for the sitemap is still allowed every bound, because a
        // site with no sitemap falls back to the walk.
        assert_eq!(
            parse_ok(&["crawl", "--sitemap-first", "https://example.org/"]),
            Action::Crawl {
                url: "https://example.org/".to_string(),
                outline: None,
                sitemap: None,
                no_sitemap: false,
                max_urls: None,
                max_depth: None,
                delay: None,
                include: Vec::new(),
                exclude: Vec::new(),
                subdomains: false,
                robots: true,
                sitemap_first: true,
            }
        );
        assert_eq!(
            parse_ok(&[
                "crawl",
                "https://example.org/",
                "--sitemap-first",
                "--outline",
                "out.scm",
                "--max-urls",
                "5",
                "--no-robots",
            ]),
            Action::Crawl {
                url: "https://example.org/".to_string(),
                outline: Some(PathBuf::from("out.scm")),
                sitemap: None,
                no_sitemap: false,
                max_urls: Some(5),
                max_depth: None,
                delay: None,
                include: Vec::new(),
                exclude: Vec::new(),
                subdomains: false,
                robots: false,
                sitemap_first: true,
            }
        );
    }

    #[test]
    fn the_sitemap_first_flag_belongs_to_crawl_alone() {
        // It is a crawl option, so a command line that is not a crawl refuses it by
        // name instead of quietly accepting a flag it will not honour.
        assert!(parse_err(&["--sitemap-first"]).contains("unknown option --sitemap-first"));
        assert!(parse_err(&["check-bookmarks", "--sitemap-first"]).contains("--sitemap-first"));
        assert!(
            parse_err(&["crawl", "--sitemap-first=1", "https://x/"]).contains("takes no value")
        );
    }

    #[test]
    fn a_bad_crawl_flag_names_what_it_wanted() {
        assert!(parse_err(&["crawl"]).contains("needs a URL"));
        assert!(parse_err(&["crawl", "--max-urls", "many", "https://x/"]).contains("whole number"));
        assert!(parse_err(&["crawl", "--delay", "-1", "https://x/"]).contains("needs a value"));
        assert!(
            parse_err(&["crawl", "--sitemap", "a", "--no-sitemap", "https://x/"])
                .contains("cannot both")
        );
        assert!(parse_err(&["crawl", "a", "b"]).contains("one URL"));
        assert!(parse_err(&["crawl", "--max-urls", "0", "https://x/"]).contains("at least one"));
    }

    #[test]
    fn fetch_list_takes_source_rows_and_its_two_bounds() {
        assert_eq!(
            parse_ok(&[
                "fetch-list",
                "--source",
                "https://example.org/easylist.txt = /tmp/easylist.txt",
            ]),
            Action::FetchList {
                sources: vec!["https://example.org/easylist.txt = /tmp/easylist.txt".to_string()],
                timeout: None,
                max_bytes: None,
            }
        );
        assert_eq!(
            parse_ok(&[
                "fetch-list",
                "--source=https://example.org/a.txt = /tmp/a.txt",
                "--source",
                "https://example.org/b.txt = /tmp/b.txt",
                "--timeout=45",
                "--max-bytes",
                "2048",
            ]),
            Action::FetchList {
                sources: vec![
                    "https://example.org/a.txt = /tmp/a.txt".to_string(),
                    "https://example.org/b.txt = /tmp/b.txt".to_string(),
                ],
                timeout: Some(45),
                max_bytes: Some(2048),
            }
        );
    }

    #[test]
    fn a_bad_fetch_list_flag_names_what_it_wanted() {
        assert!(parse_err(&["fetch-list"]).contains("at least one --source"));
        assert!(parse_err(&["fetch-list", "--source"]).contains("needs a value"));
        assert!(
            parse_err(&["fetch-list", "--source", " ", "--timeout", "5"]).contains("URL = PATH")
        );
        assert!(
            parse_err(&["fetch-list", "--source", "x = y", "--timeout", "soon"])
                .contains("whole number")
        );
        assert!(
            parse_err(&["fetch-list", "--source", "x = y", "--timeout", "0"])
                .contains("at least one")
        );
        assert!(
            parse_err(&["fetch-list", "--source", "x = y", "--max-bytes", "0"])
                .contains("at least one")
        );
        assert!(
            parse_err(&["fetch-list", "--source", "x = y", "--sitemap"]).contains("unknown option")
        );
        assert!(
            parse_err(&["fetch-list", "--source", "x = y", "extra"]).contains("fetch-list takes")
        );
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
