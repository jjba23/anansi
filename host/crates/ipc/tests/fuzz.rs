// anansi-ipc -- the host wire's fuzz smoke.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The protocol fuzz smoke `docs/quality.org` names, run in the gate.
//!
//! The quality chapter gives the protocol layer one tooling row -- "generated
//! corpus + fuzz" -- and lists "protocol fuzz smoke" among the checks CI runs.
//! This file is that smoke, and it is deliberately *not* a coverage-guided
//! fuzzer:
//!
//! - *No new dependency.*  A fuzzer is a build system, a corpus directory, a
//!   minimum-version policy and a second way to run the tests.  The attack
//!   surface here is one pure function of one `&str`, so a fifteen-line xorshift
//!   and a handful of mutations over the corpus both processes are already built
//!   against test what a fuzzer would be pointed at first, and they do it with
//!   the dependencies the crate already has.
//! - *Deterministic.*  The seed is a constant and it is printed, so a red build
//!   names the seed, the iteration and the exact line that broke it; the next run
//!   replays the same sequence instead of hoping to.
//! - *In the gate.*  `cargo test -p anansi-ipc` is what CI runs, so nobody has to
//!   remember to fuzz.
//!
//! # What this smoke claims
//!
//! For every line of `protocol/fixtures/valid-*.jsonl`, and for each of the
//! mutations below applied at a seeded random point, [`decode_line`] either
//! decodes the line -- and the decoded value re-encodes to a line that decodes
//! back to the same value -- or refuses it with one of [`DecodeError`]'s named
//! variants.  It never panics, and [`encode`] never panics on a message the
//! decoder produced.
//!
//! # What it cannot claim
//!
//! Coverage.  A deterministic mutator finds what its mutations happen to reach,
//! and it says nothing about the JSON parser under the codec (that is serde's own
//! fuzzing) or about the transport that frames the line (that is
//! `tests/socket.rs`, with real sockets).  It is a smoke in the sense the quality
//! chapter uses the word: a fast, repeatable check that the decoder survives its
//! own corpus being damaged, not the coverage-guided search this codec would get
//! if it ever grew a grammar of its own.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::{Path, PathBuf};

use anansi_ipc::{DecodeError, MAX_LINE_BYTES, decode_line, encode};

/// The seed every iteration is derived from.  It is a constant, not a clock, so
/// that a failure is replayable; change it on purpose to explore another
/// sequence, and the run says which one it used.
const SEED: u64 = 0x5eed_0fa5_1ca7_000d;

/// How many damaged lines one run decodes.
///
/// Five thousand iterations over ~100 fixture lines is roughly fifty mutations of
/// every line, which runs in well under a second: small enough to stay in the
/// gate, large enough that the mutations' random positions land all over the
/// corpus instead of at its start.
const ITERATIONS: usize = 5_000;

/// Every way this smoke damages a line.
///
/// The list is a written-out model of what a broken peer, a truncated write or a
/// bit of line noise does to a frame: cut it short, change a byte, lose a byte,
/// gain a byte, repeat a stretch, splice two messages, replace it with noise, or
/// hang JSON punctuation off its ends.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Mutation {
    /// Cut the line short at a random point.
    Truncate,
    /// Flip one bit of one byte.
    Flip,
    /// Overwrite one byte with a random one.
    Replace,
    /// Duplicate a stretch of bytes and insert the copy.
    Duplicate,
    /// Insert one random byte at a random point.
    Insert,
    /// Delete one byte.
    Delete,
    /// Delete a stretch of bytes.
    Cut,
    /// Two lines, spliced into one: the classic "the peer wrote twice".
    Wrap,
    /// Replace the whole line with random bytes.
    Noise,
    /// Add JSON punctuation before or after the line.
    Punctuate,
    /// Add a JSON key opening at a random point.
    Open,
}

impl Mutation {
    /// Every mutation, in the order iterations cycle through them, so a run
    /// covers each one and not only the ones the generator happens to like.
    const ALL: [Self; 11] = [
        Self::Truncate,
        Self::Flip,
        Self::Replace,
        Self::Duplicate,
        Self::Insert,
        Self::Delete,
        Self::Cut,
        Self::Wrap,
        Self::Noise,
        Self::Punctuate,
        Self::Open,
    ];
}

/// xorshift64*, seeded with a constant.
///
/// It is not a generator with a personality: it is here so that the same seed
/// produces the same 5,000 lines on every machine, which is the whole of what a
/// replayable failure needs.  The state is `| 1` on construction, because zero is
/// xorshift's fixed point and a seed of zero would produce one line five thousand
/// times.
struct Rng {
    state: u64,
}

impl Rng {
    /// A generator whose next sequence is `seed`'s.
    const fn new(seed: u64) -> Self {
        Self { state: seed | 1 }
    }

    /// The next value of the sequence.
    fn next_u64(&mut self) -> u64 {
        let mut x = self.state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.state = x;
        x.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }

    /// A value in `0..bound`, for a mutation's position.
    fn below(&mut self, bound: usize) -> usize {
        assert!(bound > 0, "a mutation position needs a non-empty range");
        // `bound` is a line length or a slice of one: it is far below u32::MAX in
        // this corpus and in any corpus a frame could carry.
        usize::try_from(self.next_u64() % bound as u64).expect("the remainder is below the bound")
    }

    /// One byte, uniformly, for the mutations that write a byte rather than
    /// choose a position.
    fn byte(&mut self) -> u8 {
        // The low bits of xorshift64* are the weakest, so the high half is taken:
        // a byte that is always even would never produce a `{` or a quote.
        u8::try_from((self.next_u64() >> 33) & 0xff).expect("a masked byte")
    }
}

/// `protocol/fixtures`, found from this crate's directory rather than from the
/// current working directory: a test that depended on where it was started from
/// would pass in one runner and fail in another.
fn fixtures_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../protocol/fixtures")
}

/// Every non-empty line of every `valid-*.jsonl` fixture, with the file it came
/// from so a failure can name it.
fn corpus() -> Vec<(PathBuf, usize, String)> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(fixtures_dir())
        .unwrap_or_else(|error| {
            panic!(
                "cannot read the fixture directory {}: {error}",
                fixtures_dir().display()
            )
        })
        .map(|entry| entry.expect("a fixture directory entry").path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with("valid-") && name.ends_with(".jsonl"))
        })
        .collect();
    files.sort();

    let mut lines = Vec::new();
    for file in &files {
        let text = std::fs::read_to_string(file)
            .unwrap_or_else(|error| panic!("cannot read {}: {error}", file.display()));
        for (index, line) in text.lines().enumerate() {
            let line = line.trim();
            if !line.is_empty() {
                lines.push((file.clone(), index + 1, line.to_owned()));
            }
        }
    }
    assert!(
        !lines.is_empty(),
        "no valid-*.jsonl corpus was found in {}, so this smoke would prove nothing",
        fixtures_dir().display()
    );
    lines
}

/// One damaged line, from `line` and, for the splice, `other`.
///
/// The bytes are mutated and then read back as UTF-8 with replacement, because
/// that is what the transport does before any line reaches the decoder: a
/// mutation that breaks a byte sequence is still an input the codec must refuse
/// rather than one it can never see.
fn mutate(rng: &mut Rng, mutation: Mutation, line: &str, other: &str) -> String {
    let mut bytes = line.as_bytes().to_vec();
    match mutation {
        Mutation::Truncate => {
            let at = rng.below(bytes.len() + 1);
            bytes.truncate(at);
        }
        Mutation::Flip => {
            if !bytes.is_empty() {
                let at = rng.below(bytes.len());
                bytes[at] ^= 1 << rng.below(8);
            }
        }
        Mutation::Replace => {
            if !bytes.is_empty() {
                let at = rng.below(bytes.len());
                bytes[at] = rng.byte();
            }
        }
        Mutation::Duplicate => {
            if !bytes.is_empty() {
                let from = rng.below(bytes.len());
                let to = from + rng.below(bytes.len() - from + 1);
                let copy = bytes[from..to].to_vec();
                let at = rng.below(bytes.len() + 1);
                bytes.splice(at..at, copy);
            }
        }
        Mutation::Insert => {
            let at = rng.below(bytes.len() + 1);
            bytes.insert(at, rng.byte());
        }
        Mutation::Delete => {
            if !bytes.is_empty() {
                let at = rng.below(bytes.len());
                bytes.remove(at);
            }
        }
        Mutation::Cut => {
            if !bytes.is_empty() {
                let from = rng.below(bytes.len());
                let to = from + rng.below(bytes.len() - from + 1);
                bytes.drain(from..to);
            }
        }
        Mutation::Wrap => {
            // The second line loses its framing newline on the way in, which is
            // exactly the damage a peer's half-flushed buffer does, and the
            // result is a line that is two messages or neither.
            bytes.extend_from_slice(other.as_bytes());
        }
        Mutation::Noise => {
            let length = 1 + rng.below(64);
            bytes = (0..length).map(|_| rng.byte()).collect();
        }
        Mutation::Punctuate => {
            // A whole frame with a little JSON hung on it: the shapes a peer
            // produces when it writes a value where a message belongs.
            let punctuation = *b"{}[],:\"\\";
            let byte = punctuation[rng.below(punctuation.len())];
            if rng.below(2) == 0 {
                bytes.insert(0, byte);
            } else {
                bytes.push(byte);
            }
        }
        Mutation::Open => {
            let at = rng.below(bytes.len() + 1);
            bytes.splice(at..at, *b"\"x\":");
        }
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

/// Everything the codec promises about one line, asserted.
fn survives(line: &str) {
    match decode_line(line) {
        Ok(message) => {
            let encoded = encode(&message);
            assert!(
                !encoded.contains('\n') && !encoded.contains('\r'),
                "a decoded message encoded to more than one line: {encoded:?}"
            );
            let again = decode_line(&encoded).unwrap_or_else(|error| {
                panic!("a line the codec produced did not decode: {error}\n  {encoded}")
            });
            assert_eq!(
                again, message,
                "the value changed on its way back through the codec: {encoded}"
            );
        }
        Err(error) => {
            // Every variant is named and carries the fact its name promises.  The
            // match is exhaustive over the enum on purpose: a new variant becomes
            // a compile error here instead of a refusal nobody checked.
            match &error {
                DecodeError::NotJson { reason } | DecodeError::Malformed { reason } => {
                    assert!(
                        !reason.is_empty(),
                        "a refusal with no reason says nothing about the line: {line:?}"
                    );
                }
                DecodeError::UnknownMethod { name } => {
                    assert!(
                        !name.is_empty(),
                        "an unknown method must be quoted by name: {line:?}"
                    );
                }
                DecodeError::TooLarge { len } => {
                    assert_eq!(
                        *len,
                        line.len(),
                        "a size refusal must name the length it measured"
                    );
                    assert!(
                        line.len() > MAX_LINE_BYTES,
                        "a line inside the bound was refused as too large"
                    );
                }
                DecodeError::UnsupportedVersion { got, expected } => {
                    assert_ne!(
                        got, expected,
                        "a version that is not a disagreement was refused as one"
                    );
                }
            }
        }
    }
}

/// The panic's own words, for the failure report, so a replay quotes the
/// assertion that fired and not only the input.
fn described(failure: &Box<dyn std::any::Any + Send>) -> String {
    failure
        .downcast_ref::<String>()
        .cloned()
        .or_else(|| {
            failure
                .downcast_ref::<&str>()
                .map(|text| (*text).to_owned())
        })
        .unwrap_or_else(|| "a panic with no message".to_owned())
}

#[test]
fn every_valid_line_survives_the_mutations() {
    let lines = corpus();
    eprintln!(
        "anansi-ipc fuzz smoke: seed {SEED:#018x}, {ITERATIONS} iterations over {} fixture lines",
        lines.len()
    );

    let mut rng = Rng::new(SEED);
    for iteration in 0..ITERATIONS {
        // The base line advances with the iteration, so every line of every
        // fixture is damaged at least once even though the positions are random.
        let (file, line_number, line) = &lines[iteration % lines.len()];
        let other = &lines[rng.below(lines.len())].2;
        let mutation = Mutation::ALL[iteration % Mutation::ALL.len()];
        let input = mutate(&mut rng, mutation, line, other);

        // A panic inside the codec is the bug this smoke exists to find, and it
        // must be reported with the seed and the line rather than as a bare
        // backtrace: `catch_unwind` is what turns "it panicked somewhere" into a
        // failure someone can replay.
        if let Err(failure) = catch_unwind(AssertUnwindSafe(|| survives(&input))) {
            panic!(
                "the fuzz smoke found a line the codec does not survive\n  \
                 seed: {SEED:#018x} ({SEED})\n  \
                 iteration: {iteration}\n  \
                 fixture: {}:{line_number}\n  \
                 mutation: {mutation:?}\n  \
                 input: {input:?}\n  \
                 panic: {}",
                file.display(),
                described(&failure),
            );
        }
    }
}

#[test]
fn the_bound_is_inclusive_and_one_byte_over_is_too_large() {
    // The fuzz loop mutates lines that are all comfortably inside the bound, so
    // the two edges are asserted here: a legitimate message padded with JSON
    // whitespace to exactly the bound decodes, and one byte more is refused by
    // the size rule rather than by the parser.
    let message = r#"{"id":1,"method":"quit","params":{}}"#;
    let mut at_the_bound = String::from(message);
    at_the_bound.push_str(&" ".repeat(MAX_LINE_BYTES - message.len()));
    assert_eq!(at_the_bound.len(), MAX_LINE_BYTES);
    assert!(
        decode_line(&at_the_bound).is_ok(),
        "a line exactly at the bound must still decode"
    );

    let over = format!("{}x", " ".repeat(MAX_LINE_BYTES));
    assert_eq!(over.len(), MAX_LINE_BYTES + 1);
    assert_eq!(
        decode_line(&over).expect_err("one byte over the bound must be refused"),
        DecodeError::TooLarge {
            len: MAX_LINE_BYTES + 1
        }
    );

    // The same edge through the mutations: noise is short, so a refusal of it is
    // a refusal of what it says and never the size rule again.  The count is of
    // characters because the lossy read of random bytes replaces each invalid
    // sequence with one.
    let mut rng = Rng::new(SEED);
    let noise = mutate(&mut rng, Mutation::Noise, &over, &over);
    assert!(
        noise.chars().count() <= 64,
        "noise is short, so its refusal is not a size refusal"
    );
    survives(&noise);
}
