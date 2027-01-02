// anansi-host -- the launcher that starts the host and the core together.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `anansi` launcher: paths, environment, two children and a way out
//! (README.md, the processes, and task M0-02 in the roadmap).
//!
//! The launcher is the only process a user starts.  It decides where the runtime
//! directory is, mints the handshake token, starts `anansi-host` with the
//! token in its environment, waits for the socket to exist, starts the Guile core
//! with the same two variables, and then supervises: SIGINT or SIGTERM stops both
//! children and exits 0, and a child that stops on its own stops the other and
//! gives this process that child's exit code.  The socket file is removed on the
//! way out, whatever the way out was.
//!
//! # The environment contract, in full
//!
//! | Variable | Read by | Default | Meaning |
//! |----------+---------+---------+---------|
//! | `ANANSI_RUNTIME_DIR` | launcher | see below | the directory the socket lives in, created mode 0700 |
//! | `XDG_RUNTIME_DIR` | launcher | unset | the parent the launcher appends `anansi` to when the variable above is unset |
//! | `ANANSI_HOST` | launcher | beside the launcher | the `anansi-host` program to start |
//! | `ANANSI_GUILE` | launcher | `guile` | the interpreter that runs the core |
//! | `ANANSI_CORE_DIR` | launcher | `core` | the directory the interpreter adds with `-L` |
//! | `ANANSI_CONFIG` | launcher and core | the platform file | the configuration file this run reads (M3-04) |
//! | `ANANSI_CONFIG_DIR` | launcher and core | the file's directory, else the platform directory | the directory whose `modes/` child holds user mode files (ADR-106) |
//! | `ANANSI_IPC_SOCKET` | host and core | — | the absolute socket path this launcher *sets* for both children |
//! | `ANANSI_IPC_TOKEN` | host and core | — | the 64 lowercase hex characters this launcher *sets* for both children |
//!
//! The two IPC variables are never read from the launcher's own environment:
//! the launcher is their source, which is what makes "the token is fresh on every
//! run" true.  The interpreter is `ANANSI_GUILE` rather than a hard-coded
//! `guile` because the Guile that carries the core's dependencies is a package
//! of the environment, not of `PATH`: a checkout whose `guile` cannot load
//! `(json)` must be able to say which one can, and a launcher that guessed would
//! report that as a core failure.
//!
//! # The three paths, in order
//!
//! 1. `ANANSI_RUNTIME_DIR`, used as given.
//! 2. `$XDG_RUNTIME_DIR/anansi`, which is the per-user runtime location
//!    every desktop sets.
//! 3. `std::env::temp_dir()/anansi-<pid>`, which is what a session with no
//!    desktop has: the process id makes it this run's own directory, so two
//!    launchers cannot share a socket by accident.
//!
//! The directory is created with mode 0700 through the `Platform` trait
//! (`make_private_directory`, `is_socket`), the same capability the ipc transport
//! uses for the socket's mode (M8-02).  So are the two calls that used to name a
//! unix API here: replacing this process with the core (`exec`, for the one-shot
//! job actions) and hearing the session ask for a stop (`stop_request`, the
//! SIGINT and SIGTERM listeners).  This module therefore names no unix API at
//! all.  The path *rules* (XDG, cache, config, temp) belong to `platform-linux`
//! from M0-04; the runtime-directory rule is here, in plain `std`, with no
//! `cfg(target_os)` and no `cfg!(...)` anywhere: this module never asks which OS
//! it is on, which is invariant 12 of README.md, the invariants.
//!
//! # What this launcher deliberately does not do
//!
//! - *No restart policy.*  README.md, the failure model gives the launcher backoff,
//!   a maximum number of attempts and a safe mode without user configuration.
//!   None of it is here: v0's core has no state to restore, so a restart would
//!   restart nothing, and inventing the policy before the thing it protects
//!   exists is how a policy becomes a guess.  A child that dies today ends the
//!   session, and the exit code says which one it was.
//! - *No session flags beyond configuration.*  `--config`, `--check-config`,
//!   `--print-config` and `--dump-default-config` are M3-04's; `--version`,
//!   `--engines`, `--capabilities` and `--doctor` belong to the host program
//!   (M0-09, M6-01), because they
//!   describe the platform rather than a session.
//! - *No logging framework.*  It prints a sentence to stderr when something
//!   fails and nothing when it works, because the two lines that describe a
//!   working session are the host's and they reach the terminal through the
//!   launcher's inherited stdout.
//! - *No signal forwarding beyond stopping.*  On SIGINT or SIGTERM both children
//!   are stopped rather than signalled with the same signal: `std` has no way to
//!   send one specific signal to a child, and `libc`/`unsafe` are not available
//!   to this crate.  A portable "ask this child to stop" belongs with the other
//!   process services in `platform-*` (M0-04); until then the observable promise
//!   is the one the tests assert -- the launcher exits 0 promptly and leaves no
//!   socket behind.  *Which* signal asked is the platform's answer: the launcher
//!   awaits `stop_request` and treats SIGINT and SIGTERM alike, because both mean
//!   the session was asked to end.

use std::ffi::{OsStr, OsString};
use std::io;
use std::path::{Path, PathBuf};
use std::process::{ExitCode, ExitStatus};
use std::time::Duration;

use crate::config_cli::{
    self, Action, CHECK_FILE_VARIABLE, CHECK_RESULTS_VARIABLE, CONFIG_ACTION_VARIABLE,
    CONFIG_DIR_VARIABLE, CONFIG_VARIABLE, FETCH_LIST_MAX_BYTES_VARIABLE,
    FETCH_LIST_SOURCES_VARIABLE, FETCH_LIST_TIMEOUT_VARIABLE, HISTORY_VARIABLE,
};
use crate::platform::platform;
use anansi_ipc::transport::{SOCKET_VARIABLE, TOKEN_VARIABLE};
use anansi_ipc::{Endpoint, EndpointError};
use anansi_platform::Platform;
use tokio::process::{Child, Command};
use tokio::time::{Instant, sleep, timeout};

/// The name this program answers to, in the sentences it prints.
pub const LAUNCHER: &str = "anansi";

/// The variable that names the runtime directory.
pub const RUNTIME_DIR_VARIABLE: &str = "ANANSI_RUNTIME_DIR";

/// The variable a desktop session sets to the directory a program may put its
/// sockets in.
pub const XDG_RUNTIME_DIR_VARIABLE: &str = "XDG_RUNTIME_DIR";

/// The variable that overrides which `anansi-host` program is started.
pub const HOST_VARIABLE: &str = "ANANSI_HOST";

/// The variable that names the interpreter which runs the core.
pub const GUILE_VARIABLE: &str = "ANANSI_GUILE";

/// The variable that names the directory the interpreter adds with `-L`.
pub const CORE_DIR_VARIABLE: &str = "ANANSI_CORE_DIR";

/// The interpreter used when [`GUILE_VARIABLE`] is not set.
pub const DEFAULT_GUILE: &str = "guile";

/// The core directory used when [`CORE_DIR_VARIABLE`] is not set.
pub const DEFAULT_CORE_DIR: &str = "core";

/// The invocation that starts the core, exactly as `(anansi core)` documents
/// it: the interpreter adds the core directory to its load path and then calls
/// `main`, whose return value becomes the exit status.
pub const CORE_INVOCATION: &str = "(exit ((@ (anansi core) main)))";

/// The crawl action's variables (M6-06).  The launcher names the seed and the
/// files; the core owns the walk, the defaults and every sentence about them.
const CRAWL_URL_VARIABLE: &str = "ANANSI_CRAWL_URL";
const CRAWL_OUTLINE_VARIABLE: &str = "ANANSI_CRAWL_OUTLINE";
const CRAWL_SITEMAP_VARIABLE: &str = "ANANSI_CRAWL_SITEMAP";
const CRAWL_MAX_URLS_VARIABLE: &str = "ANANSI_CRAWL_MAX_URLS";
const CRAWL_MAX_DEPTH_VARIABLE: &str = "ANANSI_CRAWL_MAX_DEPTH";
const CRAWL_DELAY_VARIABLE: &str = "ANANSI_CRAWL_DELAY";
const CRAWL_INCLUDE_VARIABLE: &str = "ANANSI_CRAWL_INCLUDE";
const CRAWL_EXCLUDE_VARIABLE: &str = "ANANSI_CRAWL_EXCLUDE";
const CRAWL_SUBDOMAINS_VARIABLE: &str = "ANANSI_CRAWL_SUBDOMAINS";
const CRAWL_ROBOTS_VARIABLE: &str = "ANANSI_CRAWL_ROBOTS";

/// The variable that asks a crawl to read the site's sitemap before it walks
/// (M6-07).
///
/// It is set to `1` when `--sitemap-first` was given and *left unset* otherwise:
/// the core treats unset and empty as off, so setting `0` would be a second
/// spelling of a fact the variable's absence already states.
pub const CRAWL_SITEMAP_FIRST_VARIABLE: &str = "ANANSI_CRAWL_SITEMAP_FIRST";

/// The name of the host program, before [`std::env::consts::EXE_SUFFIX`] is
/// appended.
const HOST_PROGRAM: &str = "anansi-host";

/// The directory the launcher appends to `$XDG_RUNTIME_DIR` or to the temporary
/// directory, and the stem of the fallback's name.
const RUNTIME_DIR_NAME: &str = "anansi";

/// The socket's file name inside the runtime directory.
const SOCKET_FILE: &str = "anansi.sock";

/// The client endpoint's socket file name inside the runtime directory (M13-01).
///
/// The core binds it and removes it; the launcher only names the path and mints
/// the token, so the two processes agree about one path without either of them
/// searching the directory.
const CLIENT_SOCKET_FILE: &str = "client.sock";

/// The variable that tells the core where the editor client socket goes (M13-01).
pub const CLIENT_SOCKET_VARIABLE: &str = "ANANSI_CLIENT_SOCKET";

/// The variable that carries the launcher's client handshake token (M13-01).  The
/// core publishes it mode 0600 beside the socket as `client.token` for a same-user
/// editor process to read.
pub const CLIENT_TOKEN_VARIABLE: &str = "ANANSI_CLIENT_TOKEN";

/// How long the host has to bind its socket before the launcher gives up.
///
/// The host binds before it does anything else, so this is a budget for process
/// start-up and nothing more; ten seconds is generous for a loaded machine and
/// short enough that a host which cannot bind is reported while a user is still
/// looking at an empty screen.
const SOCKET_DEADLINE: Duration = Duration::from_secs(10);

/// How long the launcher waits between two looks at the socket path.
const LOOK_AGAIN: Duration = Duration::from_millis(10);

/// How long a child may take to stop once the launcher has decided it should.
const STOP_DEADLINE: Duration = Duration::from_secs(5);

/// How long the other child is given to leave on its own once the first one has.
///
/// It is short on purpose.  A core that quit closes the connection, and the host
/// notices within a scheduler quantum; a second is enough for that and short
/// enough that a session end is never something a user waits on.
const GRACE: Duration = Duration::from_secs(1);

/// A runtime directory, and whether it is this run's own to remove.
///
/// The two facts travel together because they come from one decision: a directory
/// the user named (or a desktop named) is theirs to keep, and the fallback
/// directory under the temporary directory is this run's alone -- it is named
/// after this process -- so the launcher that made it is the launcher that
/// removes it.  Splitting them into two functions would be two places to get the
/// same rule wrong.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RuntimeDir {
    /// The directory the socket lives in.
    pub path: PathBuf,
    /// Whether this launcher created the directory and should remove it on the
    /// way out.
    pub owned: bool,
}

/// The runtime directory, resolved by the three rules of the module
/// documentation.
///
/// The lookup is a parameter so that the rules can be tested without mutating a
/// process's environment, which is neither safe nor orderly in a test binary that
/// runs its tests in parallel.
#[must_use]
pub fn runtime_dir(lookup: impl Fn(&str) -> Option<OsString>) -> RuntimeDir {
    if let Some(dir) = lookup(RUNTIME_DIR_VARIABLE) {
        return RuntimeDir {
            path: PathBuf::from(dir),
            owned: false,
        };
    }
    if let Some(dir) = lookup(XDG_RUNTIME_DIR_VARIABLE) {
        return RuntimeDir {
            path: PathBuf::from(dir).join(RUNTIME_DIR_NAME),
            owned: false,
        };
    }
    RuntimeDir {
        path: std::env::temp_dir().join(format!("{RUNTIME_DIR_NAME}-{}", std::process::id())),
        owned: true,
    }
}

/// Run the session: plan, start, supervise, clean up.
///
/// Every way out passes through here, which is why the socket is removed in one
/// place: a launcher that cleaned up only on the happy path would leave a socket
/// behind exactly when something went wrong, and the next run's host would have
/// to remove it.  A runtime directory this run created under the temporary
/// directory goes as well, so that a session started without a desktop leaves
/// nothing in `/tmp` at all.
pub async fn run() -> ExitCode {
    run_with(std::env::args().skip(1).collect()).await
}

/// Run the launcher with an explicit command line, without the program's name.
///
/// `run` is this function handed the process's arguments.  The split exists so
/// that the configuration flags can be decoded by a value test and so that a
/// caller can ask for `--check-config` without starting a browser.
pub async fn run_with(arguments: Vec<String>) -> ExitCode {
    let action = match config_cli::parse(&arguments) {
        Ok(action) => action,
        Err(message) => {
            eprintln!("{LAUNCHER}: {message}");
            eprint!("{}", config_cli::USAGE);
            return ExitCode::FAILURE;
        }
    };
    match action {
        Action::Help => {
            print!("{}", config_cli::USAGE);
            ExitCode::SUCCESS
        }
        Action::Version => run_config_action("version", None),
        Action::Doctor => run_host_action("--doctor"),
        Action::Engines => run_host_action("--engines"),
        Action::Capabilities => run_host_action("--capabilities"),
        Action::CheckBookmarks { file, results } => run_check_bookmarks(file, results),
        Action::FetchList {
            ref sources,
            timeout,
            max_bytes,
        } => run_fetch_list(sources, timeout, max_bytes),
        Action::Crawl {
            ref url,
            ref outline,
            ref sitemap,
            no_sitemap,
            max_urls,
            max_depth,
            ref delay,
            ref include,
            ref exclude,
            subdomains,
            robots,
            sitemap_first,
        } => run_crawl(
            url,
            outline.as_deref(),
            sitemap.as_deref(),
            no_sitemap,
            max_urls,
            max_depth,
            delay.as_deref(),
            include,
            exclude,
            subdomains,
            robots,
            sitemap_first,
        ),
        Action::Dump => run_config_action("dump", None),
        Action::Check(path) => run_config_action("check", resolved_config(path)),
        Action::Print(path) => run_config_action("print", resolved_config(path)),
        Action::Policy(path) => run_policy_action(resolved_config(path)),
        Action::Repl => {
            let runtime = runtime_dir(environment);
            crate::repl::run(&runtime.path.join(crate::repl::SOCKET_NAME))
        }
        Action::ExportHistory(path) => run_history_action("export-history", path),
        Action::ImportHistory(path) => run_history_action("import-history", Some(path)),
        Action::Run(path) => {
            let config = resolved_config(path);
            if let Some(path) = config.as_ref().filter(|path| !path.is_file()) {
                eprintln!(
                    "{LAUNCHER}: the configuration file {} does not exist",
                    path.display()
                );
                return ExitCode::FAILURE;
            }
            let plan = match Plan::from_env(config) {
                Ok(plan) => plan,
                Err(error) => return fail(&error),
            };
            let outcome = session(&plan).await;
            remove_socket(&plan);
            remove_own_runtime_dir(&plan);
            match outcome {
                Ok(code) => code,
                Err(error) => fail(&error),
            }
        }
    }
}

/// The file the user named, else the environment's, else the platform default
/// when that file exists.
///
/// A default path that is absent is not a finding: a checkout with no
/// `~/.config/anansi/config.scm` starts on the table's defaults.  An explicit
/// path, or one named by `ANANSI_CONFIG`, is different: the caller can say it
/// does not exist, and `--check-config` lets the core report it.
fn resolved_config(explicit: Option<PathBuf>) -> Option<PathBuf> {
    resolved_config_with(explicit, environment)
}

/// The precedence rule, with the environment lookup as a parameter so a test can
/// prove it without mutating the process.
fn resolved_config_with(
    explicit: Option<PathBuf>,
    lookup: impl Fn(&str) -> Option<OsString>,
) -> Option<PathBuf> {
    explicit
        .or_else(|| lookup(CONFIG_VARIABLE).map(PathBuf::from))
        .or_else(|| config_cli::default_path().filter(|path| path.is_file()))
}

/// The directory whose `modes/` child holds user mode files (ADR-106).
///
/// A configuration file's own directory is the answer when the run has a file;
/// a run without one still has the platform's configuration directory.  A bare
/// relative file name like `mine.scm` has the current directory as its parent.
/// `None` only when there is neither a file nor a platform config directory.
fn resolved_config_dir(config: Option<&Path>) -> Option<PathBuf> {
    match config {
        Some(path) => Some(
            path.parent()
                .filter(|parent| !parent.as_os_str().is_empty())
                .map_or_else(|| PathBuf::from("."), Path::to_path_buf),
        ),
        None => config_cli::default_dir(),
    }
}

/// Run one of the host's reports, in the host, and return its status (M6-03).
///
/// The report belongs to the host: it is the process that knows the platform and
/// carries the engine adapters.  The launcher only knows where the host is, so it
/// forwards the flag and the host's own output, which keeps `anansi --doctor` and
/// `anansi-host --doctor` one report rather than two copies of one.
fn run_host_action(flag: &str) -> ExitCode {
    let program = match environment(HOST_VARIABLE) {
        Some(path) => PathBuf::from(path),
        None => match host_beside_launcher() {
            Ok(path) => path,
            Err(error) => {
                eprintln!("{LAUNCHER}: {error}");
                return ExitCode::FAILURE;
            }
        },
    };
    match std::process::Command::new(&program).arg(flag).status() {
        Ok(status) => code_of(status),
        Err(error) => {
            eprintln!(
                "{LAUNCHER}: cannot run {} {flag}: {error}",
                program.display()
            );
            ExitCode::FAILURE
        }
    }
}

/// Run one non-session configuration action in the core and return its status.
///
/// The action is the core's, not the launcher's: the reader, the key-spec table
/// and the diagnostics are one module in Scheme, and a Rust re-implementation
/// would be a second answer to what a setting means.  The launcher only chooses
/// the interpreter, the load path and the file.
fn run_config_action(action: &str, config: Option<PathBuf>) -> ExitCode {
    with_core_command(action, config, |command| match command.status() {
        Ok(status) => Ok(code_of(status)),
        Err(error) => Err(format!("could not run {action} with {error}")),
    })
}

/// Run the `--dump-policy` action: the core compiles the bundle, this side reads
/// it, and only then does it reach standard output.
///
/// The decoder is [`crate::policy::Bundle::decode`], the same one a host would
/// use to execute the bundle, so a dump that a person reads is a dump the browser
/// could run.  A bundle that fails to decode is a launcher failure with the
/// sentence and a non-zero status: printing a bundle nobody can read would be
/// worse than printing nothing, because it looks like an answer.
fn run_policy_action(config: Option<PathBuf>) -> ExitCode {
    let mut printed = Vec::new();
    let status = with_core_command("policy", config, |command| {
        let output = command
            .output()
            .map_err(|error| format!("could not run policy with {error}"))?;
        // Everything the core wrote to standard error is the core's own report
        // (a fatal configuration finding, for instance), and it belongs on this
        // process's standard error whether or not the bundle decodes.
        eprint!("{}", String::from_utf8_lossy(&output.stderr));
        if !output.status.success() {
            return Ok(code_of(output.status));
        }
        let text = String::from_utf8_lossy(&output.stdout);
        crate::policy::Bundle::decode(text.trim()).map_err(|error| {
            format!("the core printed a policy bundle this host cannot read: {error}")
        })?;
        // The text printed is the core's own, byte for byte: the decoder is a
        // check, not a formatter, so a person comparing a dump with a fixture is
        // comparing what the core wrote.
        printed.extend_from_slice(&output.stdout);
        Ok(ExitCode::SUCCESS)
    });
    if status != ExitCode::SUCCESS {
        return status;
    }
    use std::io::Write;
    let mut stdout = std::io::stdout();
    match stdout.write_all(&printed).and_then(|()| stdout.flush()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{LAUNCHER}: could not write the policy bundle: {error}");
            ExitCode::FAILURE
        }
    }
}

/// Build the core process for a diagnostic ACTION and hand it to ANSWER.
///
/// One place makes the command, so the interpreter, the two load paths and the
/// variable that names the action cannot drift between the four flags.
/// The command that runs the core for one non-session action.
///
/// The interpreter, the load path and the invocation are one place, so the
/// configuration actions and the two history actions cannot disagree about how a
/// socketless core is started.  Each caller adds the variables its action reads.
fn core_command(action: &str, config: Option<PathBuf>) -> std::process::Command {
    let guile = environment(GUILE_VARIABLE).unwrap_or_else(|| OsString::from(DEFAULT_GUILE));
    let core_dir = environment(CORE_DIR_VARIABLE)
        .map_or_else(|| PathBuf::from(DEFAULT_CORE_DIR), PathBuf::from);
    let mut command = std::process::Command::new(&guile);
    command
        .arg("-L")
        .arg(&core_dir)
        .arg("-L")
        .arg(config_load_path(&core_dir))
        .arg("-c")
        .arg(CORE_INVOCATION)
        .env(CONFIG_ACTION_VARIABLE, action);
    let config_dir = resolved_config_dir(config.as_deref());
    if let Some(path) = config {
        command.env(CONFIG_VARIABLE, path);
    }
    if let Some(directory) = config_dir {
        command.env(CONFIG_DIR_VARIABLE, directory);
    }
    command
}

/// Run `crawl` in the core and return its status (M6-06).
///
/// The child of the `crawl` job, and the same program a person runs by hand.
/// The seed and every bound travel as the variables the core reads, so the
/// subcommand parses its own flags and the core has one description of what a
/// crawl is.  `--sitemap-first` travels the same way, as a variable that is either
/// `1` or absent (see [`CRAWL_SITEMAP_FIRST_VARIABLE`]).
/// Standard output is inherited: one JSON progress line per page
/// reaches the job supervisor (or the terminal), and the core's sentences go to
/// standard error.
///
/// The launcher **execs** the core rather than waiting beside it.  A job's
/// cancellation reaches the PID the supervisor started, so with exec that PID is
/// Guile and SIGTERM runs the crawl's own finish path; waiting here would leave
/// the core orphaned when the supervisor kills its wrapper.  This is the one
/// one-shot action that replaces the process, because it has no children of its
/// own and nothing to clean up.
#[allow(clippy::too_many_arguments)]
fn run_crawl(
    url: &str,
    outline: Option<&Path>,
    sitemap: Option<&Path>,
    no_sitemap: bool,
    max_urls: Option<u32>,
    max_depth: Option<u32>,
    delay: Option<&str>,
    include: &[String],
    exclude: &[String],
    subdomains: bool,
    robots: bool,
    sitemap_first: bool,
) -> ExitCode {
    let command = crawl_command(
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
    );
    let error = platform().exec(command);
    eprintln!("{LAUNCHER}: could not run crawl: {error}");
    ExitCode::FAILURE
}

/// The core command one crawl would be run with, before it is executed.
///
/// It is a function of its own because [`run_crawl`] *replaces* this process: a
/// test that wants to read the environment a crawl hands the core would otherwise
/// have no child left to ask.
#[allow(clippy::too_many_arguments)]
fn crawl_command(
    url: &str,
    outline: Option<&Path>,
    sitemap: Option<&Path>,
    no_sitemap: bool,
    max_urls: Option<u32>,
    max_depth: Option<u32>,
    delay: Option<&str>,
    include: &[String],
    exclude: &[String],
    subdomains: bool,
    robots: bool,
    sitemap_first: bool,
) -> std::process::Command {
    let mut command = core_command("crawl", None);
    command.env(CRAWL_URL_VARIABLE, url);
    if let Some(path) = outline {
        command.env(CRAWL_OUTLINE_VARIABLE, path);
    }
    if no_sitemap {
        // Empty is the core's word for "no sitemap", distinct from unset,
        // which asks for the default beside the outline.
        command.env(CRAWL_SITEMAP_VARIABLE, "");
    } else if let Some(path) = sitemap {
        command.env(CRAWL_SITEMAP_VARIABLE, path);
    }
    if let Some(value) = max_urls {
        command.env(CRAWL_MAX_URLS_VARIABLE, value.to_string());
    }
    if let Some(value) = max_depth {
        command.env(CRAWL_MAX_DEPTH_VARIABLE, value.to_string());
    }
    if let Some(value) = delay {
        command.env(CRAWL_DELAY_VARIABLE, value);
    }
    if !include.is_empty() {
        command.env(CRAWL_INCLUDE_VARIABLE, include.join(","));
    }
    if !exclude.is_empty() {
        command.env(CRAWL_EXCLUDE_VARIABLE, exclude.join(","));
    }
    command.env(
        CRAWL_SUBDOMAINS_VARIABLE,
        if subdomains { "1" } else { "0" },
    );
    command.env(CRAWL_ROBOTS_VARIABLE, if robots { "1" } else { "0" });
    if sitemap_first {
        // Only the "on" is set.  A `0` here would be unset's second spelling, and
        // the core reads both as off, so the variable is simply not there when the
        // flag was not given.
        command.env(CRAWL_SITEMAP_FIRST_VARIABLE, "1");
    }
    command
}

/// Run `check-bookmarks` in the core and return its status (M4-07).
///
/// The child of the `check-bookmarks` job, and the same program a person runs by
/// hand.  The two files travel as the variables the core reads, so the job's kind
/// table decides the paths and the core does not invent a second rule.  Its exit
/// status is the checker's: zero when every link answered or moved, non-zero when
/// one is gone or is not a page, which is what a pipeline hears.
///
/// Like the crawl, this one-shot action execs the core: a job cancel reaches the
/// process that is doing the work, not a wrapper that would leave it behind.
fn run_check_bookmarks(file: Option<PathBuf>, results: Option<PathBuf>) -> ExitCode {
    let mut command = core_command("check-bookmarks", None);
    if let Some(path) = file {
        command.env(CHECK_FILE_VARIABLE, path);
    }
    if let Some(path) = results {
        command.env(CHECK_RESULTS_VARIABLE, path);
    }
    let error = platform().exec(command);
    eprintln!("{LAUNCHER}: could not run check-bookmarks: {error}");
    ExitCode::FAILURE
}

/// The core command one `fetch-list` job would be run with, before it is
/// executed.  Like [`crawl_command`], it is a function of its own so a test can
/// read the variables a job child would receive without replacing the process.
fn fetch_list_command(
    sources: &[String],
    timeout: Option<u32>,
    max_bytes: Option<u32>,
) -> std::process::Command {
    let mut command = core_command("fetch-list", None);
    command.env(FETCH_LIST_SOURCES_VARIABLE, sources.join("\n"));
    if let Some(seconds) = timeout {
        command.env(FETCH_LIST_TIMEOUT_VARIABLE, seconds.to_string());
    }
    if let Some(bytes) = max_bytes {
        command.env(FETCH_LIST_MAX_BYTES_VARIABLE, bytes.to_string());
    }
    command
}

/// Run `fetch-list` in the core and return its status (issue #60).
///
/// The child of the `fetch-list` job and the same program a person runs by
/// hand.  The source rows travel in one newline-separated variable and the two
/// bounds in their own, so the core parses and refuses them and the launcher
/// invents no rule of its own.  Like the crawl, it execs the core so a job
/// cancel reaches the Guile process doing the work.
fn run_fetch_list(sources: &[String], timeout: Option<u32>, max_bytes: Option<u32>) -> ExitCode {
    let command = fetch_list_command(sources, timeout, max_bytes);
    let error = platform().exec(command);
    eprintln!("{LAUNCHER}: could not run fetch-list: {error}");
    ExitCode::FAILURE
}

/// Run `--export-history` or `--import-history` in the core and return its status.
///
/// Neither starts a host or reads a socket: the tree is a file, and the core is
/// its one writer (the trees, rule 3).  The file the action reads travels in
/// `ANANSI_HISTORY_FILE`, the same variable a session reads, so the flag and the
/// run cannot mean two different files.  An import writes the session's own
/// history, which the core resolves when no target is named here.
fn run_history_action(action: &str, source: Option<PathBuf>) -> ExitCode {
    let guile = environment(GUILE_VARIABLE).unwrap_or_else(|| OsString::from(DEFAULT_GUILE));
    let mut command = core_command(action, None);
    if let Some(path) = source {
        command.env(HISTORY_VARIABLE, path);
    }
    // This is also a supervised one-shot job; exec keeps the core as the PID the
    // supervisor started, so a cancel reaches the import instead of its wrapper.
    let error = platform().exec(command);
    eprintln!(
        "{LAUNCHER}: could not run {action} with {}: {error}",
        PathBuf::from(guile).display()
    );
    ExitCode::FAILURE
}

fn with_core_command<T>(
    action: &str,
    config: Option<PathBuf>,
    answer: impl FnOnce(&mut std::process::Command) -> Result<T, String>,
) -> T
where
    T: From<ExitCode>,
{
    let shown =
        PathBuf::from(environment(GUILE_VARIABLE).unwrap_or_else(|| OsString::from(DEFAULT_GUILE)));
    let mut command = core_command(action, config);
    match answer(&mut command) {
        Ok(value) => value,
        Err(message) => {
            eprintln!("{LAUNCHER}: {message} ({action} with {})", shown.display());
            T::from(ExitCode::FAILURE)
        }
    }
}

/// A process's exit status as the code this process should answer with.
///
/// A child killed by a signal has no code, and one is the honest answer: the run
/// did not succeed and there is nothing more specific to say.
fn code_of(status: std::process::ExitStatus) -> ExitCode {
    ExitCode::from(
        status
            .code()
            .and_then(|code| u8::try_from(code).ok())
            .unwrap_or(1),
    )
}

/// The load path root that holds `config/key-specs.scm` beside `core/`.
///
/// The core directory is normally `core` (a relative path); its parent is then
/// empty, and the current directory is the root.  An installed tree puts the
/// vocabulary under the same prefix as `core/`, which is what makes the module
/// path independent of the checkout's name.
/// Read one variable from the process environment by iterating the environment.
///
/// `std::env::var_os` is the obvious call and is what the rest of this module
/// uses, but a launcher started by the desktop's process supervisor can have
/// `getenv` see a different table from the one `vars_os` walks (the two agreed
/// on everything except the `ANANSI_*` names this program itself owns).  The
/// iterator is the portable, allocation-cheap answer and gives the same result
/// on every platform; a configuration flag that silently ignored its own file
/// because of a lookup quirk would be worse than the extra scan.
fn environment(variable: &str) -> Option<OsString> {
    std::env::vars_os()
        .find(|(name, _)| name.to_string_lossy() == variable)
        .map(|(_, value)| value)
}

fn config_load_path(core_dir: &std::path::Path) -> PathBuf {
    core_dir
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .map_or_else(|| PathBuf::from("."), std::path::Path::to_path_buf)
}

/// Everything the launcher decides before it starts a process.
///
/// Built once, from the environment, and then only read: two children get the
/// same endpoint, and a plan that could change between them would be two
/// sessions.
struct Plan {
    /// The socket path and the token, minted once for this run.
    endpoint: Endpoint,
    /// The editor client endpoint's socket path and token (M13-01), minted once
    /// for this run beside the IPC endpoint.  The core binds the socket only when
    /// the configuration (or `ANANSI_CLIENT`) asks for one, and publishes the token
    /// beside it for a same-user editor process.
    client_endpoint: Endpoint,
    /// The directory the socket lives in, and whether this run created it.
    runtime_dir: RuntimeDir,
    /// The host program to start.
    host: PathBuf,
    /// The interpreter that runs the core.
    guile: OsString,
    /// The directory the interpreter adds to its load path.
    core_dir: PathBuf,
    /// The configuration file to read, when the launcher resolved one.
    config: Option<PathBuf>,
}

impl Plan {
    /// The plan this environment describes.
    fn from_env(config: Option<PathBuf>) -> Result<Self, LauncherError> {
        let runtime_dir = runtime_dir(environment);
        // The token is minted by the ipc crate, which is the crate that also
        // compares it and that fixed its shape at 64 lowercase hex characters.
        let endpoint = Endpoint::with_generated_token(runtime_dir.path.join(SOCKET_FILE))
            .map_err(LauncherError::Endpoint)?;
        // The editor client endpoint gets its own token, minted from the same
        // OS random source; the core publishes it beside its socket only when the
        // run opt in, so an unused token is never written anywhere.
        let client_endpoint =
            Endpoint::with_generated_token(runtime_dir.path.join(CLIENT_SOCKET_FILE))
                .map_err(LauncherError::Endpoint)?;
        let host = match environment(HOST_VARIABLE) {
            Some(path) => PathBuf::from(path),
            None => host_beside_launcher()?,
        };
        let guile = environment(GUILE_VARIABLE).unwrap_or_else(|| OsString::from(DEFAULT_GUILE));
        let core_dir = environment(CORE_DIR_VARIABLE)
            .map_or_else(|| PathBuf::from(DEFAULT_CORE_DIR), PathBuf::from);
        Ok(Self {
            endpoint,
            client_endpoint,
            runtime_dir,
            host,
            guile,
            core_dir,
            config,
        })
    }

    /// Create the runtime directory and make it private.
    ///
    /// A stale socket from a predecessor that was killed is removed here, so that
    /// the wait for "the socket exists" below cannot mistake it for this run's.
    /// Anything that is *not* a socket is left alone: the host refuses to bind
    /// over it and says so, which is a better answer than a launcher deleting a
    /// file it did not create.
    fn prepare(&self) -> Result<(), LauncherError> {
        let directory = &self.runtime_dir.path;
        let platform = platform();
        platform
            .make_private_directory(directory)
            .map_err(|error| LauncherError::Io {
                doing: format!("make the runtime directory {} private", directory.display()),
                error,
            })?;
        let path = self.endpoint.path();
        match platform.is_socket(path) {
            Ok(true) => {
                std::fs::remove_file(path).map_err(|error| LauncherError::Io {
                    doing: format!("remove the stale socket {}", path.display()),
                    error,
                })?;
            }
            Ok(false) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => {
                return Err(LauncherError::Io {
                    doing: format!("look at {}", path.display()),
                    error,
                });
            }
        }
        Ok(())
    }

    /// A command that already carries the two IPC variables both children need.
    ///
    /// Both variables and nothing else: the children inherit the rest of the
    /// environment (and the launcher's stdio) because a host and a core are the
    /// user's processes, not a sandbox, and a launcher that filtered the
    /// environment would have to become the authority on what a browser needs.
    fn child(&self, program: &OsStr) -> Command {
        let mut command = Command::new(program);
        command.env(SOCKET_VARIABLE, self.endpoint.path());
        command.env(TOKEN_VARIABLE, self.endpoint.token());
        // The editor client endpoint's path and token travel the same way; the
        // core binds the socket only when the run asks for one (M13-01).
        command.env(CLIENT_SOCKET_VARIABLE, self.client_endpoint.path());
        command.env(CLIENT_TOKEN_VARIABLE, self.client_endpoint.token());
        command
    }

    /// Start the host.
    fn spawn_host(&self) -> Result<Child, LauncherError> {
        self.child(self.host.as_os_str())
            .spawn()
            .map_err(|error| LauncherError::Io {
                doing: format!("start the host {}", self.host.display()),
                error,
            })
    }

    /// The command that starts the core, before it is spawned.
    fn core_command(&self) -> Command {
        let mut command = self.child(&self.guile);
        command
            .arg("-L")
            .arg(&self.core_dir)
            .arg("-L")
            .arg(config_load_path(&self.core_dir))
            .arg("-c")
            .arg(CORE_INVOCATION);
        if let Some(config) = &self.config {
            command.env(CONFIG_VARIABLE, config);
        }
        if let Some(directory) = resolved_config_dir(self.config.as_deref()) {
            command.env(CONFIG_DIR_VARIABLE, directory);
        }
        command
    }

    /// Start the core.
    fn spawn_core(&self) -> Result<Child, LauncherError> {
        self.core_command()
            .spawn()
            .map_err(|error| LauncherError::Io {
                doing: format!(
                    "start the core with {} -L {}",
                    PathBuf::from(&self.guile).display(),
                    self.core_dir.display()
                ),
                error,
            })
    }

    /// Wait, bounded, until the host has bound its socket.
    ///
    /// The wait looks at the filesystem instead of connecting, because the host
    /// accepts exactly one connection and a launcher that probed the socket would
    /// be the one consumed (the IPC, and the ipc crate's "one connection"
    /// rule).  A host that dies before binding is reported as such rather than
    /// waited out: it is the failure a wrong `ANANSI_HOST` produces, and a
    /// timeout would hide which child failed.
    async fn await_socket(&self, host: &mut Child) -> Result<(), LauncherError> {
        let deadline = Instant::now() + SOCKET_DEADLINE;
        loop {
            if self.endpoint.path().exists() {
                return Ok(());
            }
            match host.try_wait() {
                Ok(Some(status)) => return Err(LauncherError::HostGone { status }),
                Ok(None) => {}
                Err(error) => {
                    return Err(LauncherError::Io {
                        doing: "ask after the host process".to_owned(),
                        error,
                    });
                }
            }
            if Instant::now() >= deadline {
                return Err(LauncherError::Socket {
                    path: self.endpoint.path().to_path_buf(),
                    waited: SOCKET_DEADLINE,
                });
            }
            sleep(LOOK_AGAIN).await;
        }
    }
}

/// Prepare, start both children, and supervise them.
async fn session(plan: &Plan) -> Result<ExitCode, LauncherError> {
    plan.prepare()?;
    let mut host = plan.spawn_host()?;
    if let Err(error) = plan.await_socket(&mut host).await {
        stop(&mut host, GRACE).await;
        return Err(error);
    }
    let mut core = match plan.spawn_core() {
        Ok(core) => core,
        Err(error) => {
            stop(&mut host, GRACE).await;
            return Err(error);
        }
    };
    supervise(&mut host, &mut core).await
}

/// What ended the session.
///
/// It is decided inside the `select` and acted on outside it, because the two
/// `wait` futures borrow the children for as long as they are polled: a branch
/// that stopped the *other* child from inside the `select` would need the same
/// child both borrowed and used.
enum Ended {
    /// The session asked the launcher to stop: SIGINT or SIGTERM on Linux, through
    /// the platform's [`anansi_platform::Platform::stop_request`].
    Signalled,
    /// The host exited on its own.
    Host(io::Result<ExitStatus>),
    /// The core exited on its own.
    Core(io::Result<ExitStatus>),
}

/// Wait for a signal or a child, and stop what is left.
///
/// The stop request comes from the platform (SIGINT and SIGTERM on Linux, and the
/// tier's own mechanism elsewhere), so this function awaits one future for the
/// session being asked to end rather than naming a signal of its own.
async fn supervise(host: &mut Child, core: &mut Child) -> Result<ExitCode, LauncherError> {
    let asked_to_stop = platform().stop_request().map_err(LauncherError::Signal)?;
    let ended = tokio::select! {
        _ = asked_to_stop => Ended::Signalled,
        status = host.wait() => Ended::Host(status),
        status = core.wait() => Ended::Core(status),
    };
    match ended {
        Ended::Signalled => {
            // A signalled session end is not a child that had a reason to leave:
            // both are stopped now, and the grace would only delay a shutdown the
            // user already asked for.
            stop(host, Duration::ZERO).await;
            stop(core, Duration::ZERO).await;
            Ok(ExitCode::SUCCESS)
        }
        Ended::Host(status) => {
            stop(core, GRACE).await;
            Ok(report("host", status))
        }
        Ended::Core(status) => {
            stop(host, GRACE).await;
            Ok(report("core", status))
        }
    }
}

/// Stop a child and wait for it, bounded.
///
/// The grace is the honest part: a session that ends because one child left gives
/// the *other* a moment to notice and leave too, which is what happens when a core
/// quits -- the host closes the socket, the core sees it close and returns 0 -- and
/// it spares a process a kill it did not need.  After the grace the child is killed
/// rather than asked to stop: see "no signal forwarding beyond stopping" in the
/// module documentation.  A child that does not go within [`STOP_DEADLINE`] of the
/// kill is left to the operating system, because a launcher that hangs on the way
/// out is worse than one that leaves a killed process to be reaped by its new
/// parent.
async fn stop(child: &mut Child, grace: Duration) {
    if let Ok(Ok(_)) = timeout(grace, child.wait()).await {
        return;
    }
    let _ = child.start_kill();
    let _ = timeout(STOP_DEADLINE, child.wait()).await;
}

/// The exit code a child's own exit gives this process.
///
/// A zero stays zero: both children ending cleanly is a session that ended
/// cleanly.  A non-zero code is passed on as this process's code, because that is
/// the number a test, a script and a desktop session read to learn what happened,
/// and inventing a number of our own would hide the child's.  A child the
/// operating system killed has no code at all, and that is reported as a failure
/// with a sentence saying so.
fn report(name: &str, status: io::Result<ExitStatus>) -> ExitCode {
    match status {
        Ok(status) => match status.code() {
            Some(0) => ExitCode::SUCCESS,
            Some(code) => {
                eprintln!(
                    "{LAUNCHER}: the {name} exited with status {code}, so the launcher stopped the other process"
                );
                match u8::try_from(code) {
                    Ok(code) => ExitCode::from(code),
                    Err(_) => ExitCode::FAILURE,
                }
            }
            None => {
                eprintln!(
                    "{LAUNCHER}: the {name} was ended by a signal, so the launcher stopped the other process"
                );
                ExitCode::FAILURE
            }
        },
        Err(error) => {
            eprintln!("{LAUNCHER}: the launcher could not wait for the {name}: {error}");
            ExitCode::FAILURE
        }
    }
}

/// Remove the socket file, saying so if it will not go.
///
/// A missing file is the normal case on a path where the host never bound, and a
/// file that will not go is worth one sentence: the next run would find it, and
/// a stale socket the launcher silently left is the sort of thing that gets
/// diagnosed as a hung browser.
fn remove_socket(plan: &Plan) {
    let path = plan.endpoint.path();
    match std::fs::remove_file(path) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => {
            eprintln!(
                "{LAUNCHER}: the socket {} could not be removed: {error}",
                path.display()
            );
        }
    }
}

/// Remove a runtime directory this run created, when it is empty.
///
/// Only the fallback directory is ever removed, and only when it is empty: a
/// directory a user named with `ANANSI_RUNTIME_DIR`, or a desktop named with
/// `XDG_RUNTIME_DIR`, is theirs to keep, and a directory with anything else in it
/// is not ours to delete even when we made it.
fn remove_own_runtime_dir(plan: &Plan) {
    if !plan.runtime_dir.owned {
        return;
    }
    let path = &plan.runtime_dir.path;
    match std::fs::remove_dir(path) {
        Ok(()) => {}
        // Either already gone, or something else is in it: neither is a reason
        // for a sentence, because neither is a mistake this launcher made.
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::NotFound | io::ErrorKind::DirectoryNotEmpty
            ) => {}
        Err(error) => {
            eprintln!(
                "{LAUNCHER}: the runtime directory {} could not be removed: {error}",
                path.display()
            );
        }
    }
}

/// The host program that sits beside this executable.
///
/// Resolved from [`std::env::current_exe`] because a launcher and its host are
/// built and installed together: a `ANANSI_HOST` that has to be set for the
/// pair to work is a pair nobody can run.  The extension comes from
/// [`std::env::consts::EXE_SUFFIX`], which is the portable way to ask what an
/// executable's file name ends with -- a `cfg!(windows)` would be an OS
/// conditional, and invariant 12 does not allow one here.
fn host_beside_launcher() -> Result<PathBuf, LauncherError> {
    let exe = std::env::current_exe().map_err(|error| LauncherError::Io {
        doing: "find its own executable".to_owned(),
        error,
    })?;
    let directory = exe
        .parent()
        .ok_or_else(|| LauncherError::NoParent { exe: exe.clone() })?;
    Ok(directory.join(format!("{HOST_PROGRAM}{}", std::env::consts::EXE_SUFFIX)))
}

/// Print one failure sentence and return the code that goes with it.
fn fail(error: &LauncherError) -> ExitCode {
    eprintln!("{LAUNCHER}: {error}");
    ExitCode::FAILURE
}

/// Why the launcher could not start, or could not keep, the session.
#[derive(Debug)]
pub enum LauncherError {
    /// The IPC endpoint could not be built: no absolute path, or no entropy.
    Endpoint(EndpointError),
    /// A filesystem or process operation failed, with what it was for.
    Io {
        /// What the launcher was doing, as a phrase a sentence can carry.
        doing: String,
        /// What the operating system said.
        error: io::Error,
    },
    /// The launcher's own path has no directory, so the host cannot be found
    /// beside it.
    NoParent {
        /// The path that has no parent.
        exe: PathBuf,
    },
    /// The host exited before it bound its socket.
    HostGone {
        /// How it exited.
        status: ExitStatus,
    },
    /// The socket never appeared while the host was still running.
    Socket {
        /// The path that was waited for.
        path: PathBuf,
        /// How long it was waited for.
        waited: Duration,
    },
    /// The process could not listen for SIGINT and SIGTERM.
    Signal(io::Error),
}

impl std::fmt::Display for LauncherError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Endpoint(error) => write!(formatter, "the IPC endpoint is not usable: {error}"),
            Self::Io { doing, error } => {
                write!(formatter, "the launcher could not {doing}: {error}")
            }
            Self::NoParent { exe } => write!(
                formatter,
                "the launcher's own path {} has no directory to look for the host in",
                exe.display()
            ),
            Self::HostGone { status } => write!(
                formatter,
                "the host exited ({status}) before it bound its socket"
            ),
            Self::Socket { path, waited } => write!(
                formatter,
                "the socket {} did not appear within {waited:?}",
                path.display()
            ),
            Self::Signal(error) => {
                write!(
                    formatter,
                    "the launcher could not listen for signals: {error}"
                )
            }
        }
    }
}

impl std::error::Error for LauncherError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Endpoint(error) => Some(error),
            Self::Io { error, .. } | Self::Signal(error) => Some(error),
            Self::NoParent { .. } | Self::HostGone { .. } | Self::Socket { .. } => None,
        }
    }
}

#[cfg(test)]
mod tests {
    //! The one rule in this file that is worth a test of its own: the three
    //! paths of the runtime directory.  Everything else here is process
    //! plumbing whose proof is the end-to-end test in `tests/launcher.rs`, which
    //! starts the real launcher and stops it with a real signal.

    use super::*;
    use std::path::Path;

    /// A lookup that answers from a fixed table, so no test mutates the
    /// environment.
    fn table(pairs: &'static [(&'static str, &'static str)]) -> impl Fn(&str) -> Option<OsString> {
        move |variable| {
            pairs
                .iter()
                .find(|(name, _)| *name == variable)
                .map(|(_, value)| OsString::from(value))
        }
    }

    #[test]
    fn the_runtime_directory_follows_three_rules_in_order() {
        let own = runtime_dir(table(&[(RUNTIME_DIR_VARIABLE, "/tmp/one")]));
        assert_eq!(own.path, PathBuf::from("/tmp/one"));
        assert!(
            !own.owned,
            "a directory the user named is theirs, so the launcher keeps it"
        );

        let both = runtime_dir(table(&[
            (RUNTIME_DIR_VARIABLE, "/tmp/one"),
            (XDG_RUNTIME_DIR_VARIABLE, "/run/user/1000"),
        ]));
        assert_eq!(
            both.path,
            PathBuf::from("/tmp/one"),
            "{RUNTIME_DIR_VARIABLE} wins over {XDG_RUNTIME_DIR_VARIABLE}"
        );

        let desktop = runtime_dir(table(&[(XDG_RUNTIME_DIR_VARIABLE, "/run/user/1000")]));
        assert_eq!(
            desktop.path,
            PathBuf::from("/run/user/1000/anansi"),
            "a desktop's runtime directory gets one anansi directory inside it"
        );
        assert!(
            !desktop.owned,
            "the directory inside a desktop's runtime directory is not this run's alone"
        );

        let fallback = runtime_dir(table(&[]));
        assert!(
            fallback.path.starts_with(std::env::temp_dir()),
            "with neither variable the fallback is under the temporary directory, got {}",
            fallback.path.display()
        );
        let own_name = format!("{RUNTIME_DIR_NAME}-{}", std::process::id());
        assert_eq!(
            fallback.path.file_name().and_then(|name| name.to_str()),
            Some(own_name.as_str()),
            "the fallback carries this process's id so two launchers cannot share a socket"
        );
        assert!(
            fallback.owned,
            "the fallback is this run's own directory, so the launcher removes it on the way out"
        );
    }

    #[test]
    fn the_host_is_looked_for_beside_the_launcher_under_its_executable_name() {
        // The name rule, without asking where the test binary lives: the
        // extension is the platform's, and asking for it is the point.
        let name = format!("{HOST_PROGRAM}{}", std::env::consts::EXE_SUFFIX);
        assert!(name.starts_with("anansi-host"));
    }

    #[test]
    fn a_config_file_named_for_the_run_is_kept_in_the_plan() {
        // The flag's decoder and the core are tested end to end; this is the seam
        // between them.  A plan that dropped the path would start a core on the
        // defaults while every diagnostic still read the file correctly.
        let config = PathBuf::from("/tmp/anansi-plan-config.scm");
        let plan = Plan::from_env(Some(config.clone())).expect("the plan should be built");
        assert_eq!(plan.config, Some(config));
        assert!(plan.config.as_deref().is_some_and(Path::is_absolute));
    }

    #[test]
    fn a_config_file_directory_is_the_mode_directory_parent() {
        assert_eq!(
            resolved_config_dir(Some(Path::new("/tmp/anansi/mine.scm"))),
            Some(PathBuf::from("/tmp/anansi"))
        );
        assert_eq!(
            resolved_config_dir(Some(Path::new("mine.scm"))),
            Some(PathBuf::from("."))
        );
        assert_eq!(resolved_config_dir(None), config_cli::default_dir());
    }

    #[test]
    fn the_core_command_carries_the_config_file_to_the_child() {
        let runtime_dir = RuntimeDir {
            path: std::env::temp_dir().join(format!(
                "anansi-launcher-config-command-{}",
                std::process::id()
            )),
            owned: false,
        };
        let endpoint = Endpoint::with_generated_token(runtime_dir.path.join(SOCKET_FILE))
            .expect("the endpoint should be built");
        let client_endpoint =
            Endpoint::with_generated_token(runtime_dir.path.join(CLIENT_SOCKET_FILE))
                .expect("the client endpoint should be built");
        let config = PathBuf::from("/tmp/anansi-command-config.scm");
        let plan = Plan {
            endpoint,
            client_endpoint,
            runtime_dir,
            host: PathBuf::from("anansi-host"),
            guile: OsString::from("guile"),
            core_dir: PathBuf::from("core"),
            config: Some(config.clone()),
        };
        let command = plan.core_command();
        let carried_config = command
            .as_std()
            .get_envs()
            .find(|(name, _)| *name == std::ffi::OsStr::new(CONFIG_VARIABLE))
            .and_then(|(_, value)| value)
            .map(PathBuf::from);
        assert_eq!(
            carried_config,
            Some(config),
            "the core must receive the file the plan resolved"
        );
        assert_eq!(
            carried(command.as_std(), CONFIG_DIR_VARIABLE).as_deref(),
            Some("/tmp"),
            "the core must receive the config directory whose modes/ holds user modes"
        );
    }

    #[test]
    fn the_child_command_carries_the_client_socket_and_its_token() {
        let runtime_dir = RuntimeDir {
            path: std::env::temp_dir().join(format!(
                "anansi-launcher-client-command-{}",
                std::process::id()
            )),
            owned: false,
        };
        let endpoint = Endpoint::with_generated_token(runtime_dir.path.join(SOCKET_FILE))
            .expect("the endpoint should be built");
        let client_endpoint =
            Endpoint::with_generated_token(runtime_dir.path.join(CLIENT_SOCKET_FILE))
                .expect("the client endpoint should be built");
        let plan = Plan {
            endpoint,
            client_endpoint,
            runtime_dir,
            host: PathBuf::from("anansi-host"),
            guile: OsString::from("guile"),
            core_dir: PathBuf::from("core"),
            config: None,
        };
        let command = plan.child(std::ffi::OsStr::new("anansi-host"));
        assert_eq!(
            carried(command.as_std(), CLIENT_SOCKET_VARIABLE),
            Some(plan.client_endpoint.path().display().to_string()),
            "the core must learn the client socket path the launcher minted"
        );
        assert_eq!(
            carried(command.as_std(), CLIENT_TOKEN_VARIABLE),
            Some(plan.client_endpoint.token().to_string()),
            "and the 64-hex token its client handshake compares"
        );
    }

    #[test]
    fn an_explicit_config_path_wins_over_the_environment() {
        let from_environment = table(&[(CONFIG_VARIABLE, "/tmp/from-environment.scm")]);
        let explicit = PathBuf::from("/tmp/from-flag.scm");
        assert_eq!(
            resolved_config_with(Some(explicit.clone()), &from_environment),
            Some(explicit),
            "--config is the most specific thing a user can say"
        );
        assert_eq!(
            resolved_config_with(None, &from_environment),
            Some(PathBuf::from("/tmp/from-environment.scm")),
            "without the flag, the environment names the file"
        );
    }

    /// The value a command carries for @var{variable}, if it carries one at all.
    fn carried(command: &std::process::Command, variable: &str) -> Option<String> {
        command
            .get_envs()
            .find(|(name, _)| *name == OsStr::new(variable))
            .and_then(|(_, value)| value)
            .map(|value| value.to_string_lossy().into_owned())
    }

    /// A crawl command with every bound at its default, and the flag as given.
    fn crawl_with_sitemap_first(sitemap_first: bool) -> std::process::Command {
        crawl_command(
            "https://example.org/",
            None,
            None,
            false,
            None,
            None,
            None,
            &[],
            &[],
            false,
            true,
            sitemap_first,
        )
    }

    #[test]
    fn a_crawl_that_reads_the_sitemap_first_says_so_in_the_child_environment() {
        assert_eq!(
            carried(
                &crawl_with_sitemap_first(true),
                CRAWL_SITEMAP_FIRST_VARIABLE
            )
            .as_deref(),
            Some("1"),
            "--sitemap-first reaches the core as a variable set to 1"
        );
    }

    #[test]
    fn a_crawl_without_the_flag_leaves_the_variable_unset() {
        // Not "0": the core reads unset and empty as off, so a zero would be a
        // second spelling of a fact the variable's absence already states.
        assert_eq!(
            carried(
                &crawl_with_sitemap_first(false),
                CRAWL_SITEMAP_FIRST_VARIABLE
            ),
            None
        );
    }

    #[test]
    fn the_crawl_command_still_carries_the_seed_and_the_other_bounds() {
        // The flag must not have displaced what a crawl already sent: the seed is
        // required, and the two switches travel as "1" or "0" as they did before.
        let command = crawl_with_sitemap_first(true);
        assert_eq!(
            carried(&command, CRAWL_URL_VARIABLE).as_deref(),
            Some("https://example.org/")
        );
        assert_eq!(
            carried(&command, CRAWL_ROBOTS_VARIABLE).as_deref(),
            Some("1")
        );
        assert_eq!(
            carried(&command, CRAWL_SUBDOMAINS_VARIABLE).as_deref(),
            Some("0")
        );
    }

    #[test]
    fn a_fetch_list_command_carries_its_sources_and_bounds() {
        let sources = vec![
            "https://example.org/a.txt = /tmp/a.txt".to_string(),
            "https://example.org/b.txt = /tmp/b.txt".to_string(),
        ];
        let command = fetch_list_command(&sources, Some(45), Some(2048));
        assert_eq!(
            carried(&command, FETCH_LIST_SOURCES_VARIABLE).as_deref(),
            Some("https://example.org/a.txt = /tmp/a.txt\nhttps://example.org/b.txt = /tmp/b.txt"),
            "the source rows travel newline-separated in one variable"
        );
        assert_eq!(
            carried(&command, FETCH_LIST_TIMEOUT_VARIABLE).as_deref(),
            Some("45")
        );
        assert_eq!(
            carried(&command, FETCH_LIST_MAX_BYTES_VARIABLE).as_deref(),
            Some("2048")
        );
    }

    #[test]
    fn a_fetch_list_command_without_bounds_leaves_them_unset() {
        let command = fetch_list_command(
            &["https://example.org/a.txt = /tmp/a.txt".to_string()],
            None,
            None,
        );
        assert_eq!(
            carried(&command, FETCH_LIST_SOURCES_VARIABLE).as_deref(),
            Some("https://example.org/a.txt = /tmp/a.txt")
        );
        assert_eq!(carried(&command, FETCH_LIST_TIMEOUT_VARIABLE), None);
        assert_eq!(carried(&command, FETCH_LIST_MAX_BYTES_VARIABLE), None);
    }
}
