// anansi-host -- one real site crawled through the launcher, the core and araneola.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M6-06 at the program's door: `anansi crawl` fetches a local site, obeys its
//! robots.txt, writes the outline and the sitemap, and never asks for the page
//! robots.txt refuses.
//!
//! The site is a `TcpListener` in this test, so the walk is real HTTP with no
//! network and no fixed port.  The launcher is the real binary; the interpreter,
//! the core directory and the sibling checkout are the caller's, because the
//! Guile that carries `(json)` and araneola is a property of the machine's
//! environment.  A machine without them prints a named skip and nothing else:
//! README.md, the testing and CI chapter, "a test that cannot run on a runner is skipped with a
//! named reason, never silently passed."

use std::ffi::OsString;
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};

/// The core directory of this checkout, derived from the crate's own manifest.
fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

/// The interpreter the launcher will use: the environment's, or its own default.
fn interpreter() -> OsString {
    std::env::var_os("ANANSI_GUILE").unwrap_or_else(|| OsString::from("guile"))
}

/// The load path this test's children use: the pinned araneola checkout first,
/// then whatever the caller's environment names.
///
/// `maak ci` sets `GUILE_LOAD_PATH=./core:.` for the Rust tests, so without the
/// checkout the crawl would skip in the gate even when the sibling is present.
fn guile_load_path() -> OsString {
    let checkout = core_dir()
        .parent()
        .expect("the core directory has a parent")
        .join("siblings/checkouts/araneola/src");
    let mut paths = vec![checkout];
    if let Some(existing) = std::env::var_os("GUILE_LOAD_PATH") {
        paths.extend(std::env::split_paths(&existing));
    }
    std::env::join_paths(paths).expect("a load path can be joined")
}

/// Whether this machine has the core and the pinned araneola, with the reason
/// when it does not.
fn can_crawl() -> Result<(), String> {
    let core = core_dir();
    let root = core.parent().unwrap_or_else(|| Path::new("."));
    let output = Command::new(interpreter())
        .arg("-L")
        .arg(&core)
        .arg("-L")
        .arg(root)
        .arg("-c")
        .arg(
            "(use-modules (anansi core) (anansi internal araneola)) \
             (unless (araneola-crawl-available?) \
               (error \"the pinned araneola's crawl modules are not loaded\"))",
        )
        .env("GUILE_LOAD_PATH", guile_load_path())
        .output()
        .map_err(|error| format!("the interpreter could not be run: {error}"))?;
    if output.status.success() {
        return Ok(());
    }
    let last = String::from_utf8_lossy(&output.stderr)
        .lines()
        .rfind(|line| !line.trim().is_empty())
        .unwrap_or("it printed nothing")
        .trim()
        .to_owned();
    Err(format!("the core or araneola cannot load: {last}"))
}

/// A directory removed when the test ends, however it ends.
struct TemporaryDirectory(PathBuf);

impl TemporaryDirectory {
    fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "anansi-m6-06-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("the clock is after 1970")
                .subsec_nanos()
        ));
        std::fs::create_dir_all(&path).expect("a temporary directory");
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TemporaryDirectory {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// One HTTP answer, with the connection closed after it.
fn answer(stream: &mut TcpStream, status: &str, content_type: &str, body: &str) {
    let response = format!(
        "HTTP/1.1 {status}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(response.as_bytes());
    let _ = stream.flush();
}

/// A page of the fixture site.  `port` is in every absolute URL because the
/// listener's port is not known until it is bound.  `sitemap` says whether the
/// site publishes one: robots.txt then names `/sitemap.xml`, which lists `/a`
/// and `/b` and nothing else.
fn page(port: u16, path: &str, sitemap: bool) -> (String, String) {
    let root = format!("http://127.0.0.1:{port}");
    let (status, body) = match path {
        "/robots.txt" => (
            "200 OK",
            if sitemap {
                format!("User-agent: *\nDisallow: /private\nSitemap: {root}/sitemap.xml\n")
            } else {
                "User-agent: *\nDisallow: /private\n".to_string()
            },
        ),
        "/sitemap.xml" if sitemap => (
            "200 OK",
            format!(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\
                 <urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\
                 <url><loc>{root}/a</loc></url>\
                 <url><loc>{root}/b</loc></url>\
                 </urlset>"
            ),
        ),
        "/" => (
            "200 OK",
            format!(
                "<html><head><title>Root</title></head><body>\
                 <a href=\"{root}/a\">a</a>\
                 <a href=\"{root}/b\">b</a>\
                 <a href=\"{root}/b-canon\">b canonical</a>\
                 <a href=\"{root}/private\">private</a>\
                 <a href=\"https://elsewhere.example/\">elsewhere</a>\
                 <a href=\"{root}/missing\">missing</a>\
                 </body></html>"
            ),
        ),
        "/a" => (
            "200 OK",
            format!(
                "<html><head><title>A</title>\
                 <meta name=\"robots\" content=\"noindex\"></head>\
                 <body><a href=\"{root}/c\">c</a></body></html>"
            ),
        ),
        "/b" => (
            "200 OK",
            format!(
                "<html><head><title>B</title>\
                 <link rel=\"canonical\" href=\"{root}/b-canon\"></head>\
                 <body></body></html>"
            ),
        ),
        "/b-canon" => (
            "200 OK",
            "<html><head><title>B canonical</title></head><body></body></html>".to_string(),
        ),
        "/c" => (
            "200 OK",
            "<html><head><title>C</title></head><body></body></html>".to_string(),
        ),
        "/private" => (
            "200 OK",
            "<html><head><title>Private</title></head><body></body></html>".to_string(),
        ),
        "/missing" => ("404 Not Found", String::new()),
        _ => ("404 Not Found", String::new()),
    };
    let content_type = if path == "/robots.txt" {
        "text/plain; charset=utf-8"
    } else {
        "text/html; charset=utf-8"
    };
    (format!("{status}|{content_type}"), body)
}

/// Serve the fixture on `listener` until `stop` is set, recording every path.
///
/// `pause` is how long each answer waits before it is written.  The ordinary
/// crawl uses zero; the cancellation test uses a pause long enough that the
/// first progress line arrives while later pages are still being fetched.
fn serve(
    listener: TcpListener,
    stop: Arc<AtomicBool>,
    seen: Arc<Mutex<Vec<String>>>,
    pause: Duration,
    sitemap: bool,
) {
    listener
        .set_nonblocking(true)
        .expect("the listener can be polled");
    while !stop.load(Ordering::Relaxed) {
        match listener.accept() {
            Ok((mut stream, _)) => {
                let mut reader = BufReader::new(stream.try_clone().expect("a second handle"));
                let mut request = String::new();
                if reader.read_line(&mut request).is_err() {
                    continue;
                }
                let path = request.split_whitespace().nth(1).unwrap_or("/").to_string();
                seen.lock().expect("the request log").push(path.clone());
                if !pause.is_zero() {
                    thread::sleep(pause);
                }
                let port = listener.local_addr().expect("a bound address").port();
                let (head, body) = page(port, &path, sitemap);
                let mut parts = head.splitn(2, '|');
                let status = parts.next().unwrap_or("200 OK");
                let content_type = parts.next().unwrap_or("text/html; charset=utf-8");
                answer(&mut stream, status, content_type, &body);
            }
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(5));
            }
            Err(error) => panic!("the fixture listener failed: {error}"),
        }
    }
}

/// The launcher command for a crawl of `root`, writing into `directory`.
fn crawl_command(root: &str, directory: &Path) -> Command {
    crawl_command_with(root, directory, false)
}

/// The same, with `--sitemap-first` when the test asks for the site's sitemap
/// before any page.
fn crawl_command_with(root: &str, directory: &Path, sitemap_first: bool) -> Command {
    let outline = directory.join("outline.scm");
    let sitemap = directory.join("sitemap.xml");
    let mut command = Command::new(env!("CARGO_BIN_EXE_anansi"));
    command.args([
        "crawl",
        root,
        "--outline",
        outline.to_str().expect("a UTF-8 temporary path"),
        "--sitemap",
        sitemap.to_str().expect("a UTF-8 temporary path"),
        "--delay",
        "0",
        "--max-urls",
        "20",
    ]);
    if sitemap_first {
        command.arg("--sitemap-first");
    }
    command
        .env("ANANSI_GUILE", interpreter())
        .env("ANANSI_CORE_DIR", core_dir())
        .env("GUILE_LOAD_PATH", guile_load_path())
        .env("XDG_DATA_HOME", directory)
        .env_remove("ANANSI_IPC_SOCKET")
        .env_remove("ANANSI_IPC_TOKEN");
    command
}

/// Run the launcher's crawl and return its output.
fn crawl(root: &str, directory: &Path) -> Output {
    crawl_command(root, directory)
        .output()
        .expect("the launcher is built beside this test")
}

/// Run the launcher's crawl with the site's sitemap read before any page.
fn crawl_first(root: &str, directory: &Path) -> Output {
    crawl_command_with(root, directory, true)
        .output()
        .expect("the launcher is built beside this test")
}

/// A fixture server and the handles a test uses to stop it and read its log.
struct Fixture {
    port: u16,
    stop: Arc<AtomicBool>,
    seen: Arc<Mutex<Vec<String>>>,
    server: thread::JoinHandle<()>,
}

fn start_server(pause: Duration, sitemap: bool) -> Fixture {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a loopback listener");
    let port = listener.local_addr().expect("a bound address").port();
    let stop = Arc::new(AtomicBool::new(false));
    let seen = Arc::new(Mutex::new(Vec::new()));
    let server = {
        let stop = Arc::clone(&stop);
        let seen = Arc::clone(&seen);
        thread::spawn(move || serve(listener, stop, seen, pause, sitemap))
    };
    Fixture {
        port,
        stop,
        seen,
        server,
    }
}

#[test]
fn a_crawl_writes_the_outline_and_the_sitemap_and_skips_robots() {
    if let Err(reason) = can_crawl() {
        eprintln!("m6-06 crawl: skip -- {reason}");
        return;
    }

    let Fixture {
        port,
        stop,
        seen,
        server,
    } = start_server(Duration::ZERO, false);
    let root = format!("http://127.0.0.1:{port}/");

    let directory = TemporaryDirectory::new("crawl");
    let output = crawl(&root, directory.path());

    stop.store(true, Ordering::Relaxed);
    server.join().expect("the fixture server stops");

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "the crawl failed: stdout {stdout:?}, stderr {stderr:?}"
    );
    assert!(
        stdout.contains("\"fraction\"") && stdout.contains("outline "),
        "the job's progress is one JSON line per page, and the last line names the files: {stdout:?}"
    );
    assert!(
        stderr.contains("outline") && stderr.contains("sitemap"),
        "the person's summary names both files: {stderr:?}"
    );

    let outline = std::fs::read_to_string(directory.path().join("outline.scm"))
        .expect("the outline the result named");
    for path in ["/", "/a", "/b", "/b-canon", "/c"] {
        assert!(
            outline.contains(&format!("\"http://127.0.0.1:{port}{path}\"")),
            "the outline is missing {path}: {outline}"
        );
    }
    assert!(
        !outline.contains(&format!("\"http://127.0.0.1:{port}/private\"")),
        "robots.txt kept /private out of the outline: {outline}"
    );
    assert!(
        !outline.contains("elsewhere.example"),
        "another site is not crawled: {outline}"
    );
    assert!(
        !outline.contains(&format!("\"http://127.0.0.1:{port}/missing\"")),
        "a page that does not answer is not a node: {outline}"
    );

    let sitemap = std::fs::read_to_string(directory.path().join("sitemap.xml"))
        .expect("the sitemap the result named");
    for path in ["/", "/b-canon", "/c"] {
        assert!(
            sitemap.contains(&format!("<loc>http://127.0.0.1:{port}{path}</loc>")),
            "the sitemap is missing {path}: {sitemap}"
        );
    }
    assert!(
        !sitemap.contains(&format!("<loc>http://127.0.0.1:{port}/a</loc>")),
        "a noindex page is not listed: {sitemap}"
    );
    assert!(
        !sitemap.contains(&format!("<loc>http://127.0.0.1:{port}/private</loc>")),
        "a robots refusal is not listed: {sitemap}"
    );

    let seen = seen.lock().expect("the request log");
    assert!(
        !seen.iter().any(|path| path == "/private"),
        "the server was never asked for a refused page: {seen:?}"
    );
    assert!(
        seen.iter().any(|path| path == "/missing"),
        "the missing page was attempted, and is one error: {seen:?}"
    );
}

#[test]
fn a_sitemap_first_crawl_offers_the_sitemap_without_fetching_a_page() {
    if let Err(reason) = can_crawl() {
        eprintln!("m6-07 sitemap: skip -- {reason}");
        return;
    }

    let Fixture {
        port,
        stop,
        seen,
        server,
    } = start_server(Duration::ZERO, true);
    let root = format!("http://127.0.0.1:{port}/");
    let directory = TemporaryDirectory::new("sitemap-first");
    let output = crawl_first(&root, directory.path());

    stop.store(true, Ordering::Relaxed);
    server.join().expect("the fixture server stops");

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "the sitemap reading failed: stdout {stdout:?}, stderr {stderr:?}"
    );
    assert!(
        stderr.contains("sitemap:") && stderr.contains("outline"),
        "the summary says the pages came from the sitemap and names the file: {stderr:?}"
    );

    let outline = std::fs::read_to_string(directory.path().join("outline.scm"))
        .expect("the outline the sitemap reading writes");
    assert!(
        outline.contains("(source \"sitemap\")"),
        "the outline's root says where the pages came from: {outline}"
    );
    for path in ["/a", "/b"] {
        assert!(
            outline.contains(&format!("\"http://127.0.0.1:{port}{path}\"")),
            "the sitemap's page {path} is offered: {outline}"
        );
    }
    assert!(
        !directory.path().join("sitemap.xml").exists(),
        "a sitemap that was read is not written back as a crawl's sitemap"
    );

    let seen = seen.lock().expect("the request log");
    assert!(
        !seen.iter().any(|path| path == "/"),
        "no page was fetched: {seen:?}"
    );
    assert!(
        !seen.iter().any(|path| path == "/a" || path == "/b"),
        "not one page the sitemap listed was fetched: {seen:?}"
    );
    assert!(
        seen.iter().any(|path| path == "/sitemap.xml"),
        "the sitemap robots.txt named was fetched: {seen:?}"
    );
}

#[test]
fn a_site_without_a_sitemap_falls_back_to_the_bounded_crawl() {
    if let Err(reason) = can_crawl() {
        eprintln!("m6-07 fallback: skip -- {reason}");
        return;
    }

    let Fixture {
        port,
        stop,
        seen,
        server,
    } = start_server(Duration::ZERO, false);
    let root = format!("http://127.0.0.1:{port}/");
    let directory = TemporaryDirectory::new("sitemap-fallback");
    let output = crawl_first(&root, directory.path());

    stop.store(true, Ordering::Relaxed);
    server.join().expect("the fixture server stops");

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        output.status.success(),
        "the fallback crawl failed: stdout {stdout:?}, stderr {stderr:?}"
    );
    let outline = std::fs::read_to_string(directory.path().join("outline.scm"))
        .expect("the fallback crawl writes its outline");
    assert!(
        outline.contains("(source \"crawl\")"),
        "the outline says the pages came from a crawl: {outline}"
    );
    assert!(
        outline.contains(&format!("\"http://127.0.0.1:{port}/\"")),
        "the seed was crawled: {outline}"
    );
    assert!(
        directory.path().join("sitemap.xml").exists(),
        "the bounded M6-06 walk still writes its sitemap"
    );

    let seen = seen.lock().expect("the request log");
    assert!(
        seen.iter().any(|path| path == "/"),
        "the site was walked when it published no sitemap: {seen:?}"
    );
}

#[test]
fn a_cancelled_crawl_writes_what_it_has_and_leaves_no_child() {
    if let Err(reason) = can_crawl() {
        eprintln!("m6-06 cancel: skip -- {reason}");
        return;
    }

    let Fixture {
        port,
        stop,
        seen,
        server,
    } = start_server(Duration::from_millis(300), false);
    let root = format!("http://127.0.0.1:{port}/");
    let directory = TemporaryDirectory::new("cancel");
    let mut child = crawl_command(&root, directory.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("the launcher starts");

    // Drain progress in a thread so the pipe cannot fill while this test waits.
    let stdout = child.stdout.take().expect("progress is piped");
    let (sender, receiver) = mpsc::channel();
    thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if sender.send(line).is_err() {
                break;
            }
        }
    });
    let first = receiver
        .recv_timeout(Duration::from_secs(20))
        .expect("a progress line arrives");
    assert!(
        first.contains("\"urls\":1"),
        "the first page is reported before the stop: {first}"
    );

    // The launcher execs the core, so this PID is the crawl itself.
    let signalled = Command::new("kill")
        .arg("-TERM")
        .arg(child.id().to_string())
        .status()
        .expect("kill is available");
    assert!(signalled.success(), "SIGTERM reached the crawl");

    let deadline = Instant::now() + Duration::from_secs(10);
    let status = loop {
        if let Some(status) = child.try_wait().expect("the child can be waited for") {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            panic!("the crawl did not stop within ten seconds");
        }
        thread::sleep(Duration::from_millis(20));
    };
    stop.store(true, Ordering::Relaxed);
    server.join().expect("the fixture server stops");

    assert!(status.success(), "a cancel is a clean end, not a failure");
    let outline = std::fs::read_to_string(directory.path().join("outline.scm"))
        .expect("a cancelled crawl still writes its outline");
    assert!(
        outline.contains(&format!("\"http://127.0.0.1:{port}/\"")),
        "the outline keeps the page it fetched: {outline}"
    );
    let sitemap = std::fs::read_to_string(directory.path().join("sitemap.xml"))
        .expect("a cancelled crawl still closes its sitemap");
    assert!(
        sitemap.contains(&format!("<loc>http://127.0.0.1:{port}/</loc>")),
        "the sitemap is a whole document with the fetched page: {sitemap}"
    );
    assert!(
        sitemap.trim_end().ends_with("</urlset>"),
        "the sitemap has its closing element: {sitemap}"
    );
    let seen = seen.lock().expect("the request log");
    assert!(
        !seen.iter().any(|path| path == "/private"),
        "robots.txt is still obeyed when the crawl stops: {seen:?}"
    );
}
