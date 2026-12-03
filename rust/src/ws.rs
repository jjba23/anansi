// navigisto -- an Emacs-like browser whose engine is a choice, not a fact
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! A WebSocket client, because Chrome's DevTools protocol is a WebSocket
//! and Guile has no sockets of its own.
//!
//! It is the smallest client a debugger needs: the handshake, text frames
//! out, text frames in, and ping answered with pong.  Binary frames are
//! read as text rather than refused, because a screenshot the browser
//! never asked for must not stop a page, and close is the end of the
//! stream rather than an error.

use std::io::{Read, Write};
use std::net::TcpStream;
use std::time::{SystemTime, UNIX_EPOCH};

pub struct WebSocket {
    stream: TcpStream,
}

pub fn split(url: &str) -> Result<(String, u16, String), String> {
    let rest = url
        .strip_prefix("ws://")
        .or_else(|| url.strip_prefix("wss://"))
        .ok_or_else(|| format!("not a websocket url: {}", url))?;
    let (authority, path) = match rest.find('/') {
        Some(index) => (&rest[..index], &rest[index..]),
        None => (rest, "/"),
    };
    let (host, port) = match authority.rfind(':') {
        Some(index) => (
            authority[..index].to_string(),
            authority[index + 1..]
                .parse::<u16>()
                .map_err(|_| format!("bad port in {}", authority))?,
        ),
        None => (authority.to_string(), 80),
    };
    Ok((host, port, path.to_string()))
}

impl WebSocket {
    pub fn connect(url: &str) -> Result<WebSocket, String> {
        let (host, port, path) = split(url)?;
        let mut stream =
            TcpStream::connect((host.as_str(), port)).map_err(|error| error.to_string())?;
        let key = base64(&random_bytes());
        let request = format!(
            "GET {} HTTP/1.1\r\nHost: {}:{}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {}\r\nSec-WebSocket-Version: 13\r\n\r\n",
            path, host, port, key
        );
        stream
            .write_all(request.as_bytes())
            .map_err(|error| error.to_string())?;
        let mut head = Vec::new();
        let mut byte = [0u8; 1];
        while head.len() < 8192 {
            match stream.read(&mut byte) {
                Ok(0) => return Err("the handshake ended early".to_string()),
                Ok(_) => head.push(byte[0]),
                Err(error) => return Err(error.to_string()),
            }
            if head.ends_with(b"\r\n\r\n") {
                break;
            }
        }
        let head = String::from_utf8_lossy(&head).to_string();
        if !head.starts_with("HTTP/1.1 101") && !head.starts_with("HTTP/1.0 101") {
            return Err(format!("the handshake was refused: {}", head));
        }
        Ok(WebSocket { stream })
    }

    fn read_exact(&mut self, count: usize) -> Result<Vec<u8>, String> {
        let mut buffer = vec![0u8; count];
        self.stream
            .read_exact(&mut buffer)
            .map_err(|error| error.to_string())?;
        Ok(buffer)
    }

    fn send_frame(&mut self, opcode: u8, payload: &[u8]) -> Result<(), String> {
        let mut frame = Vec::new();
        frame.push(0x80 | opcode);
        let length = payload.len();
        if length < 126 {
            frame.push(0x80 | length as u8);
        } else if length <= 65535 {
            frame.push(0x80 | 126);
            frame.extend_from_slice(&(length as u16).to_be_bytes());
        } else {
            frame.push(0x80 | 127);
            frame.extend_from_slice(&(length as u64).to_be_bytes());
        }
        let mask = random_bytes();
        frame.extend_from_slice(&mask[..4]);
        let masked: Vec<u8> = payload
            .iter()
            .enumerate()
            .map(|(index, byte)| byte ^ mask[index % 4])
            .collect();
        frame.extend_from_slice(&masked);
        self.stream
            .write_all(&frame)
            .map_err(|error| error.to_string())?;
        self.stream.flush().map_err(|error| error.to_string())
    }

    fn read_frame(&mut self) -> Result<(u8, Vec<u8>, bool), String> {
        let first = self.read_exact(1)?[0];
        let second = self.read_exact(1)?[0];
        let finished = first & 0x80 != 0;
        let opcode = first & 0x0f;
        let masked = second & 0x80 != 0;
        let mut length = (second & 0x7f) as u64;
        if length == 126 {
            let bytes = self.read_exact(2)?;
            length = u16::from_be_bytes([bytes[0], bytes[1]]) as u64;
        } else if length == 127 {
            let bytes = self.read_exact(8)?;
            let mut array = [0u8; 8];
            array.copy_from_slice(&bytes);
            length = u64::from_be_bytes(array);
        }
        let mask = if masked {
            Some(self.read_exact(4)?)
        } else {
            None
        };
        let mut payload = self.read_exact(length as usize)?;
        if let Some(mask) = mask {
            for (index, byte) in payload.iter_mut().enumerate() {
                *byte ^= mask[index % 4];
            }
        }
        Ok((opcode, payload, finished))
    }

    pub fn send_text(&mut self, text: &str) -> Result<(), String> {
        self.send_frame(0x1, text.as_bytes())
    }

    pub fn recv_text(&mut self) -> Result<Option<String>, String> {
        let mut message = Vec::new();
        loop {
            let (opcode, payload, finished) = self.read_frame()?;
            match opcode {
                0x1 | 0x2 => {
                    message.extend_from_slice(&payload);
                    if finished {
                        return Ok(Some(String::from_utf8_lossy(&message).to_string()));
                    }
                }
                0x0 => {
                    message.extend_from_slice(&payload);
                    if finished {
                        return Ok(Some(String::from_utf8_lossy(&message).to_string()));
                    }
                }
                0x8 => return Ok(None),
                0x9 => {
                    self.send_frame(0xA, &payload)?;
                }
                _ => {}
            }
        }
    }
}

fn random_bytes() -> Vec<u8> {
    let seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.subsec_nanos() as u64 ^ duration.as_secs())
        .unwrap_or(0x9e3779b97f4a7c15)
        ^ (std::process::id() as u64).wrapping_mul(0x2545f4914f6cdd1d);
    let mut state = seed | 1;
    let mut bytes = Vec::with_capacity(16);
    for _ in 0..16 {
        // xorshift64: enough to make the handshake key unpredictable to
        // another page on the same computer, which is what the key is for.
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        bytes.push(state as u8);
    }
    bytes
}

fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let first = chunk[0] as u32;
        let second = chunk.get(1).copied().unwrap_or(0) as u32;
        let third = chunk.get(2).copied().unwrap_or(0) as u32;
        let triple = (first << 16) | (second << 8) | third;
        out.push(ALPHABET[((triple >> 18) & 63) as usize] as char);
        out.push(ALPHABET[((triple >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(ALPHABET[((triple >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(ALPHABET[(triple & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}
