// navigisto -- an Emacs-like browser whose engine is a choice, not a fact
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The Rust host: what Guile on this computer cannot do for itself.
//!
//! Three things, and each is a mechanism rather than a decision.  Guile has
//! HTTP and pipes but no sockets of its own, and two of the four engines
//! speak sockets: Chrome's DevTools protocol is a WebSocket and Firefox's
//! Marionette is a TCP port, so this program spawns a program, opens a
//! socket, reads a line and writes a line.  And a window is a toolkit's
//! job -- shaping text into glyphs, scaling it, reading a key through an
//! input method -- so this program also owns the GTK surface the browser
//! paints a page on, in `gui`.
//!
//! Nothing here knows what a page is: the window is told where a run of
//! text goes and what colour it is, and it answers with what a person did.
//! Which run is a link, where a line wraps and what the mode line says are
//! the browser's business, in Scheme, which is what keeps a page reading
//! the same whichever engine fetched it.
//!
//! It speaks the same JSON lines the browser does: a request with a
//! number, a method and its arguments, and a reply with the same number,
//! whether it worked, and either a value or the reason.  What the window
//! adds is the other direction: an event line, which is a request nobody
//! numbered because nobody asked for it.

mod gui;
mod json;
mod ws;

use json::Json;
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;

/// The lock every line of output is written under.
///
/// Two threads write to the wire: the one answering a request and the one
/// running the window, and two lines written at once are two lines the
/// browser would read as one broken line.
static OUTPUT: Mutex<()> = Mutex::new(());

/// Write one JSON line to the browser, whichever thread is writing it.
pub fn emit(value: &Json) {
    let _writing = OUTPUT
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    println!("{}", value.text());
    let _ = std::io::stdout().flush();
}

enum Handle {
    Child(Child),
    WebSocket(ws::WebSocket),
    Tcp(BufReader<TcpStream>, TcpStream),
}

struct Host {
    handles: HashMap<u64, Handle>,
    next: u64,
}

fn main() {
    // GTK owns the main thread, because a widget touched from a thread that
    // does not own it is a program that crashes where nobody can see why.
    // So the wire is the thread that is not the window's -- and a computer
    // with no display runs the wire on the main thread, with no window to
    // send anything to, which is how an engine is still fetched by a script
    // on a machine that has never had a screen.
    match gui::start() {
        Some(broker) => {
            std::thread::spawn(move || wire(Some(broker)));
            gui::run();
        }
        None => wire(None),
    }
}

/// Answer requests until the browser closes the wire, and return then.
fn wire(broker: Option<gui::Broker>) {
    let stdin = std::io::stdin();
    let mut host = Host {
        handles: HashMap::new(),
        next: 1,
    };
    for line in stdin.lock().lines() {
        let line = match line {
            Ok(line) => line,
            Err(_) => break,
        };
        if line.trim().is_empty() {
            continue;
        }
        let request = match json::parse(&line) {
            Ok(request) => request,
            Err(reason) => {
                emit(&failure(0, &reason));
                continue;
            }
        };
        let number = request.get("id").and_then(|id| id.as_u64()).unwrap_or(0);
        let method = request
            .get("method")
            .and_then(|method| method.as_str())
            .unwrap_or("")
            .to_string();
        let params = request
            .get("params")
            .cloned()
            .unwrap_or(Json::Obj(Vec::new()));
        let reply = match method.as_str() {
            // The window's methods are the ones that have to run where GTK
            // is, so they are sent to the thread that owns it and waited
            // for.  Everything else is this thread's and runs here, which
            // is what keeps a socket's wait from freezing the page.
            "gui-open" | "gui-draw" | "gui-title" | "gui-clipboard-set" | "gui-close" => {
                match &broker {
                    Some(broker) => broker.call(&method, &params),
                    None => Err(gui::display_error()),
                }
            }
            _ => host.call(&method, &params),
        };
        let closed = method == "gui-close";
        emit(&match reply {
            Ok(value) => Json::obj(vec![
                ("id", Json::Num(number as f64)),
                ("ok", Json::Bool(true)),
                ("value", value),
            ]),
            Err(reason) => failure(number, &reason),
        });
        if closed {
            break;
        }
    }
    // The wire is closed, so there is nobody left to draw for: a host that
    // outlived the browser would be a window on a screen with no browser
    // behind it, or a process a person has to find and kill.
    std::process::exit(0);
}

fn failure(number: u64, reason: &str) -> Json {
    Json::obj(vec![
        ("id", Json::Num(number as f64)),
        ("ok", Json::Bool(false)),
        ("error", Json::string(reason)),
    ])
}

fn string(params: &Json, key: &str) -> String {
    params
        .get(key)
        .and_then(|value| value.as_str())
        .unwrap_or("")
        .to_string()
}

fn number(params: &Json, key: &str) -> u64 {
    params
        .get(key)
        .and_then(|value| value.as_u64())
        .unwrap_or(0)
}

impl Host {
    fn handle(&mut self) -> u64 {
        let number = self.next;
        self.next += 1;
        number
    }

    fn call(&mut self, method: &str, params: &Json) -> Result<Json, String> {
        match method {
            "spawn" => self.spawn(params),
            "ws-connect" => self.ws_connect(params),
            "ws-send" => self.ws_send(params),
            "ws-recv" => self.ws_recv(params),
            "tcp-connect" => self.tcp_connect(params),
            "tcp-port" => self.tcp_port(params),
            "tcp-send" => self.tcp_send(params),
            "tcp-recv-line" => self.tcp_recv_line(params),
            "tcp-recv-frame" => self.tcp_recv_frame(params),
            "close" => self.close(params),
            "which" => Ok(Json::Str(which(&string(params, "program")))),
            other => Err(format!("no method named {}", other)),
        }
    }

    fn spawn(&mut self, params: &Json) -> Result<Json, String> {
        let program = string(params, "program");
        let arguments: Vec<String> = params
            .get("args")
            .and_then(|args| args.as_arr())
            .map(|args| {
                args.iter()
                    .filter_map(|argument| argument.as_str().map(|text| text.to_string()))
                    .collect()
            })
            .unwrap_or_default();
        let wait_for = string(params, "wait_for");
        let mut child = Command::new(&program)
            .args(&arguments)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| format!("could not start {}: {}", program, error))?;
        let mut url = "".to_string();
        if let Some(stderr) = child.stderr.take() {
            let mut reader = BufReader::new(stderr);
            if wait_for.is_empty() {
                // Nothing to wait for: the stderr is drained in the
                // background, because a program whose pipe fills would
                // stop drawing the page it was started to draw.
                std::thread::spawn(move || {
                    let mut buffer = [0u8; 4096];
                    let mut stderr = reader;
                    while let Ok(count) = stderr.read(&mut buffer) {
                        if count == 0 {
                            break;
                        }
                    }
                });
            } else {
                let mut line = String::new();
                loop {
                    line.clear();
                    match reader.read_line(&mut line) {
                        Ok(0) => break,
                        Ok(_) => {
                            if let Some(index) = line.find(&wait_for) {
                                url = line[index + wait_for.len()..].trim().to_string();
                                break;
                            }
                        }
                        Err(_) => break,
                    }
                }
                std::thread::spawn(move || {
                    let mut buffer = [0u8; 4096];
                    let mut stderr = reader;
                    while let Ok(count) = stderr.read(&mut buffer) {
                        if count == 0 {
                            break;
                        }
                    }
                });
            }
        }
        let pid = child.id() as f64;
        let handle = self.handle();
        self.handles.insert(handle, Handle::Child(child));
        Ok(Json::obj(vec![
            ("handle", Json::Num(handle as f64)),
            ("pid", Json::Num(pid)),
            ("url", Json::Str(url)),
        ]))
    }

    fn ws_connect(&mut self, params: &Json) -> Result<Json, String> {
        let url = string(params, "url");
        let socket = ws::WebSocket::connect(&url)?;
        let handle = self.handle();
        self.handles.insert(handle, Handle::WebSocket(socket));
        Ok(Json::obj(vec![("handle", Json::Num(handle as f64))]))
    }

    fn ws_send(&mut self, params: &Json) -> Result<Json, String> {
        let handle = number(params, "handle");
        let text = string(params, "text");
        match self.handles.get_mut(&handle) {
            Some(Handle::WebSocket(socket)) => {
                socket.send_text(&text)?;
                Ok(Json::Null)
            }
            _ => Err(format!("no websocket named {}", handle)),
        }
    }

    fn ws_recv(&mut self, params: &Json) -> Result<Json, String> {
        let handle = number(params, "handle");
        match self.handles.get_mut(&handle) {
            Some(Handle::WebSocket(socket)) => match socket.recv_text()? {
                Some(text) => Ok(Json::obj(vec![("text", Json::Str(text))])),
                None => Ok(Json::Null),
            },
            _ => Err(format!("no websocket named {}", handle)),
        }
    }

    fn tcp_connect(&mut self, params: &Json) -> Result<Json, String> {
        let host = string(params, "host");
        let port = number(params, "port") as u16;
        let stream = TcpStream::connect((host.as_str(), port))
            .map_err(|error| format!("could not reach {}:{}: {}", host, port, error))?;
        let reader = BufReader::new(stream.try_clone().map_err(|error| error.to_string())?);
        let handle = self.handle();
        self.handles.insert(handle, Handle::Tcp(reader, stream));
        Ok(Json::obj(vec![("handle", Json::Num(handle as f64))]))
    }

    fn tcp_port(&mut self, _params: &Json) -> Result<Json, String> {
        // The port is taken by binding it and letting it go, because a
        // browser that picked a number from a table would be a browser
        // another render had already picked the same number from.
        let listener = TcpListener::bind(("127.0.0.1", 0))
            .map_err(|error| format!("could not take a port: {}", error))?;
        let port = listener
            .local_addr()
            .map_err(|error| error.to_string())?
            .port();
        drop(listener);
        Ok(Json::obj(vec![("port", Json::Num(port as f64))]))
    }

    fn tcp_send(&mut self, params: &Json) -> Result<Json, String> {
        let handle = number(params, "handle");
        let text = string(params, "text");
        match self.handles.get_mut(&handle) {
            Some(Handle::Tcp(_, writer)) => {
                writer
                    .write_all(text.as_bytes())
                    .map_err(|error| error.to_string())?;
                writer.flush().map_err(|error| error.to_string())?;
                Ok(Json::Null)
            }
            _ => Err(format!("no socket named {}", handle)),
        }
    }

    fn tcp_recv_frame(&mut self, params: &Json) -> Result<Json, String> {
        // Marionette writes `123:{...}' and then nothing: a reader that
        // waited for a newline behind it would wait for the engine to close,
        // and the engine would be waiting for the reader.  The length counts
        // bytes, and the body is returned without the frame's bracket, so a
        // page with a bracket in it is not cut short.
        let handle = number(params, "handle");
        match self.handles.get_mut(&handle) {
            Some(Handle::Tcp(reader, _)) => {
                let mut byte = [0u8; 1];
                let mut head = String::new();
                loop {
                    match reader.read(&mut byte) {
                        Ok(0) => return Ok(Json::Null),
                        Ok(_) => {
                            let ch = byte[0] as char;
                            head.push(ch);
                            if ch == ':' {
                                break;
                            }
                            if head.len() > 16 {
                                return Err("the frame has no length".to_string());
                            }
                        }
                        Err(error) => return Err(error.to_string()),
                    }
                }
                let digits: String = head
                    .trim_start_matches('<')
                    .trim_end_matches(':')
                    .to_string();
                let length: usize = digits
                    .parse()
                    .map_err(|_| "the frame's length is not a number".to_string())?;
                let mut body = vec![0u8; length];
                reader
                    .read_exact(&mut body)
                    .map_err(|error| error.to_string())?;
                // The frame is a length and then the body; the body is
                // what the protocol speaks, and a reader that looked for
                // the frame's closing bracket would stop at the first `>'
                // inside an HTML page.
                Ok(Json::obj(vec![(
                    "text",
                    Json::Str(String::from_utf8_lossy(&body).to_string()),
                )]))
            }
            _ => Err(format!("no socket named {}", handle)),
        }
    }

    fn tcp_recv_line(&mut self, params: &Json) -> Result<Json, String> {
        let handle = number(params, "handle");
        match self.handles.get_mut(&handle) {
            Some(Handle::Tcp(reader, _)) => {
                let mut line = String::new();
                match reader.read_line(&mut line) {
                    Ok(0) => Ok(Json::Null),
                    Ok(_) => Ok(Json::obj(vec![("text", Json::Str(line))])),
                    Err(error) => Err(error.to_string()),
                }
            }
            _ => Err(format!("no socket named {}", handle)),
        }
    }

    fn close(&mut self, params: &Json) -> Result<Json, String> {
        let handle = number(params, "handle");
        match self.handles.remove(&handle) {
            Some(Handle::Child(mut child)) => {
                let _ = child.kill();
                let _ = child.wait();
                Ok(Json::Null)
            }
            Some(_) => Ok(Json::Null),
            None => Ok(Json::Null),
        }
    }
}

fn which(program: &str) -> String {
    if program.is_empty() {
        return String::new();
    }
    match Command::new("sh")
        .arg("-c")
        .arg(format!("command -v {}", program))
        .output()
    {
        Ok(output) if output.status.success() => {
            String::from_utf8_lossy(&output.stdout).trim().to_string()
        }
        _ => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_port_is_taken_and_released() {
        let mut host = Host {
            handles: HashMap::new(),
            next: 1,
        };
        let reply = host.tcp_port(&Json::Null).expect("a port is taken");
        let port = reply
            .get("port")
            .and_then(|port| port.as_u64())
            .unwrap_or(0);
        assert!(port > 0, "the port is a number");
    }
}
