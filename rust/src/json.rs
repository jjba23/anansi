// navigisto -- an Emacs-like browser whose engine is a choice, not a fact
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! A small JSON reader and writer, because the host has to speak JSON and
//! a JSON crate is a dependency an installation would have to build before
//! it could start a browser.
//!
//! The reader is strict and the writer is small on purpose: a message the
//! host writes is built by the host, and a message it reads is JSON a
//! protocol produced, so a reader that guessed at malformed input would be
//! guessing on the protocol's behalf.

use std::fmt::Write as _;

#[derive(Debug, Clone)]
pub enum Json {
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
}

impl Json {
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Obj(pairs) => pairs.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::Str(text) => Some(text),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Json::Num(number) => Some(*number),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        self.as_f64().map(|number| number as u64)
    }

    pub fn as_arr(&self) -> Option<&[Json]> {
        match self {
            Json::Arr(items) => Some(items),
            _ => None,
        }
    }

    pub fn string(text: &str) -> Json {
        Json::Str(text.to_string())
    }

    pub fn obj(pairs: Vec<(&str, Json)>) -> Json {
        Json::Obj(pairs.into_iter().map(|(k, v)| (k.to_string(), v)).collect())
    }

    pub fn write(&self, out: &mut String) {
        match self {
            Json::Null => out.push_str("null"),
            Json::Bool(true) => out.push_str("true"),
            Json::Bool(false) => out.push_str("false"),
            Json::Num(number) => {
                if number.fract() == 0.0 && number.abs() < 1e15 {
                    let _ = write!(out, "{}", *number as i64);
                } else {
                    let _ = write!(out, "{}", number);
                }
            }
            Json::Str(text) => write_string(text, out),
            Json::Arr(items) => {
                out.push('[');
                for (index, item) in items.iter().enumerate() {
                    if index > 0 {
                        out.push(',');
                    }
                    item.write(out);
                }
                out.push(']');
            }
            Json::Obj(pairs) => {
                out.push('{');
                for (index, (key, value)) in pairs.iter().enumerate() {
                    if index > 0 {
                        out.push(',');
                    }
                    write_string(key, out);
                    out.push(':');
                    value.write(out);
                }
                out.push('}');
            }
        }
    }

    pub fn text(&self) -> String {
        let mut out = String::new();
        self.write(&mut out);
        out
    }
}

fn write_string(text: &str, out: &mut String) {
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if (ch as u32) < 32 => {
                let _ = write!(out, "\\u{:04x}", ch as u32);
            }
            ch => out.push(ch),
        }
    }
    out.push('"');
}

pub fn parse(text: &str) -> Result<Json, String> {
    let mut parser = Parser {
        chars: text.chars().collect(),
        at: 0,
    };
    let value = parser.value()?;
    parser.space();
    if parser.at != parser.chars.len() {
        return Err(format!("trailing content at {}", parser.at));
    }
    Ok(value)
}

struct Parser {
    chars: Vec<char>,
    at: usize,
}

impl Parser {
    fn space(&mut self) {
        while self.at < self.chars.len() && matches!(self.chars[self.at], ' ' | '\t' | '\n' | '\r')
        {
            self.at += 1;
        }
    }

    fn peek(&self) -> Option<char> {
        self.chars.get(self.at).copied()
    }

    fn take(&mut self) -> Option<char> {
        let ch = self.peek();
        if ch.is_some() {
            self.at += 1;
        }
        ch
    }

    fn expect(&mut self, wanted: char) -> Result<(), String> {
        match self.take() {
            Some(ch) if ch == wanted => Ok(()),
            Some(ch) => Err(format!("expected {} at {}, found {}", wanted, self.at, ch)),
            None => Err(format!("expected {} at end of input", wanted)),
        }
    }

    fn literal(&mut self, word: &str, value: Json) -> Result<Json, String> {
        for wanted in word.chars() {
            self.expect(wanted)?;
        }
        Ok(value)
    }

    fn value(&mut self) -> Result<Json, String> {
        self.space();
        match self.peek() {
            None => Err("unexpected end of input".to_string()),
            Some('{') => self.object(),
            Some('[') => self.array(),
            Some('"') => Ok(Json::Str(self.string()?)),
            Some('t') => self.literal("true", Json::Bool(true)),
            Some('f') => self.literal("false", Json::Bool(false)),
            Some('n') => self.literal("null", Json::Null),
            Some(ch) if ch == '-' || ch.is_ascii_digit() => self.number(),
            Some(ch) => Err(format!("unexpected {} at {}", ch, self.at)),
        }
    }

    fn object(&mut self) -> Result<Json, String> {
        self.expect('{')?;
        let mut pairs = Vec::new();
        self.space();
        if self.peek() == Some('}') {
            self.at += 1;
            return Ok(Json::Obj(pairs));
        }
        loop {
            self.space();
            let key = self.string()?;
            self.space();
            self.expect(':')?;
            let value = self.value()?;
            pairs.push((key, value));
            self.space();
            match self.take() {
                Some(',') => continue,
                Some('}') => break,
                Some(ch) => return Err(format!("expected , or }} at {}, found {}", self.at, ch)),
                None => return Err("unterminated object".to_string()),
            }
        }
        Ok(Json::Obj(pairs))
    }

    fn array(&mut self) -> Result<Json, String> {
        self.expect('[')?;
        let mut items = Vec::new();
        self.space();
        if self.peek() == Some(']') {
            self.at += 1;
            return Ok(Json::Arr(items));
        }
        loop {
            items.push(self.value()?);
            self.space();
            match self.take() {
                Some(',') => continue,
                Some(']') => break,
                Some(ch) => return Err(format!("expected , or ] at {}, found {}", self.at, ch)),
                None => return Err("unterminated array".to_string()),
            }
        }
        Ok(Json::Arr(items))
    }

    fn string(&mut self) -> Result<String, String> {
        self.expect('"')?;
        let mut text = String::new();
        loop {
            match self.take() {
                None => return Err("unterminated string".to_string()),
                Some('"') => return Ok(text),
                Some('\\') => match self.take() {
                    Some('"') => text.push('"'),
                    Some('\\') => text.push('\\'),
                    Some('/') => text.push('/'),
                    Some('b') => text.push('\u{0008}'),
                    Some('f') => text.push('\u{000c}'),
                    Some('n') => text.push('\n'),
                    Some('r') => text.push('\r'),
                    Some('t') => text.push('\t'),
                    Some('u') => {
                        let high = self.hex4()?;
                        // A character outside the basic plane is two
                        // escapes, so a reader that took the first one
                        // for a character would draw two halves of a
                        // letter instead of the letter.
                        let code = if (0xd800..0xdc00).contains(&high) {
                            self.expect('\\')?;
                            self.expect('u')?;
                            let low = self.hex4()?;
                            0x10000 + ((high - 0xd800) << 10) + (low.wrapping_sub(0xdc00))
                        } else {
                            high
                        };
                        text.push(char::from_u32(code).unwrap_or('\u{fffd}'));
                    }
                    Some(ch) => return Err(format!("bad escape \\{}", ch)),
                    None => return Err("unterminated escape".to_string()),
                },
                Some(ch) => text.push(ch),
            }
        }
    }

    fn hex4(&mut self) -> Result<u32, String> {
        let mut code = 0u32;
        for _ in 0..4 {
            let ch = self.take().ok_or("bad \\u escape")?;
            let digit = ch.to_digit(16).ok_or("bad \\u escape")?;
            code = code * 16 + digit;
        }
        Ok(code)
    }

    fn number(&mut self) -> Result<Json, String> {
        let start = self.at;
        if self.peek() == Some('-') {
            self.at += 1;
        }
        while self
            .peek()
            .map(|ch| ch.is_ascii_digit() || matches!(ch, '.' | 'e' | 'E' | '+' | '-'))
            .unwrap_or(false)
        {
            self.at += 1;
        }
        let literal: String = self.chars[start..self.at].iter().collect();
        literal
            .parse::<f64>()
            .map(Json::Num)
            .map_err(|_| format!("bad number {}", literal))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(text: &str) -> Json {
        parse(text).expect("the message is JSON")
    }

    #[test]
    fn a_message_is_written_and_read_back() {
        let json = Json::obj(vec![
            ("id", Json::Num(1.0)),
            ("method", Json::string("navigate")),
            (
                "params",
                Json::obj(vec![("url", Json::string("https://one"))]),
            ),
        ]);
        assert_eq!(read(&json.text()).text(), json.text());
    }

    #[test]
    fn a_title_with_a_letter_of_two_bytes_is_one_letter() {
        let page = read("{\"title\":\"caf\u{e9}\"}");
        assert_eq!(page.get("title").and_then(Json::as_str), Some("caf\u{e9}"));
    }

    #[test]
    fn a_letter_outside_the_basic_plane_is_one_letter() {
        let message = read("{\"title\":\"\\ud83d\\ude00\"}");
        assert_eq!(
            message.get("title").and_then(Json::as_str),
            Some("\u{1f600}")
        );
    }

    #[test]
    fn a_failure_is_a_failure_rather_than_a_value() {
        let reply = read("{\"ok\":false,\"error\":\"closed\"}");
        assert!(matches!(reply.get("ok"), Some(Json::Bool(false))));
        assert_eq!(reply.get("error").and_then(Json::as_str), Some("closed"));
    }
}
