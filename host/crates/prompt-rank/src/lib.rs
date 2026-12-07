// navigisto-prompt-rank -- fuzzy ranking for prompt rows.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Fuzzy ranking for prompt rows (README.org, Section 7.3; task M2-02).
//!
//! The scorer is a port of `hittir`'s `src/fuzzy.rs` (MIT, same author), with
//! its six tests.  It deliberately keeps that scorer's rules rather than
//! inventing a second notion of a good match:
//!
//! - characters must appear in order, so `ffx` finds `Firefox`;
//! - a match at a word start is worth more than one in the middle;
//! - a run of consecutive characters is worth more than scattered ones;
//! - a shorter haystack beats a longer one;
//! - an empty query is not a filter and matches everything equally.
//!
//! On top of the port this crate adds the two pieces the prompt needs: a
//! bounded top-N selection that does not sort a hundred thousand rows, and a
//! clockless debouncer.  Ranking is pure: no I/O, no thread, no `Instant`, so
//! the host can call it from a request and a test can call it without a clock.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

use std::cmp::{Ordering, Reverse};
use std::time::Duration;

/// A row a prompt can offer, borrowed for the length of one ranking.
///
/// The id is the row's identity; `title` and `detail` are the text a person
/// reads and the fuzzy scorer searches.  An empty `detail` is the same as no
/// detail: the scorer matches the title alone.
#[derive(Clone, Copy, Debug)]
pub struct Candidate<'a> {
    /// The row's identity in the prompt.
    pub id: &'a str,
    /// The row's primary text.
    pub title: &'a str,
    /// The row's secondary text, or `""` when it has none.
    pub detail: &'a str,
}

impl<'a> Candidate<'a> {
    /// A candidate with `id`, `title` and `detail`.
    #[must_use]
    pub const fn new(id: &'a str, title: &'a str, detail: &'a str) -> Self {
        Self { id, title, detail }
    }
}

/// One candidate's place in a ranking.
///
/// `index` is the candidate's position in the slice that was ranked, not a
/// score-derived ordinal; the caller uses it to recover the full row (and its
/// id).  `score` is the hittir score, higher being better.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Match {
    /// The candidate's position in the input slice.
    pub index: usize,
    /// The candidate's fuzzy score.
    pub score: i32,
}

/// Whether the character before a match starts a word in the things a launcher
/// searches: the beginning, a space between words, a separator of a
/// reverse-DNS id, or a path.
fn starts_word(previous: Option<char>) -> bool {
    previous.is_none()
        || previous
            .is_some_and(|character| matches!(character, ' ' | '-' | '_' | '.' | '/' | ':' | '('))
}

/// The match score (higher is better), or [`None`] when `needle` is not a
/// subsequence of `haystack`.
///
/// An empty query is not a filter: everything matches, equally.  Matching is
/// ASCII-case-insensitive, exactly as hittir's scorer is.
///
/// The scan walks characters once and keeps the previous character instead of
/// collecting the haystack into a `Vec<char>` first.  The original hittir code
/// allocates that vector for every candidate; at a hundred thousand rows the
/// allocation is most of the cost, while the score is unchanged.
#[must_use]
pub fn score(needle: &str, haystack: &str) -> Option<i32> {
    if needle.is_empty() {
        return Some(0);
    }

    // The C scorer hittir was ported from subtracts a byte length; keep that for
    // parity even though the scan itself is over characters.
    let byte_length = haystack.len();
    let mut characters = haystack.chars();
    let mut position = 0usize;
    let mut previous: Option<char> = None;
    let mut streak = 0i32;
    let mut total = 0i32;

    for wanted in needle
        .chars()
        .map(|character| character.to_ascii_lowercase())
    {
        let start = position;
        let mut matched = None;
        for character in characters.by_ref() {
            if character.to_ascii_lowercase() == wanted {
                matched = Some((position, previous));
                previous = Some(character);
                position += 1;
                break;
            }
            previous = Some(character);
            position += 1;
        }
        let (matched_position, before) = matched?;
        let offset = matched_position - start;
        let consecutive = offset == 0 && streak > 0;
        let streak_bonus = if consecutive { 6 + streak } else { 0 };
        let word_bonus = if starts_word(before) { 14 } else { 0 };
        streak = if offset == 0 { streak + 1 } else { 1 };
        total += 10 + word_bonus + streak_bonus;
    }

    Some(total - (byte_length / 8) as i32)
}

/// The index of the best-scoring candidate, or [`None`] when none matches.
///
/// Ties keep the earlier candidate: the caller's order is the second key.
#[must_use]
pub fn best(needle: &str, candidates: &[&str]) -> Option<usize> {
    candidates
        .iter()
        .enumerate()
        .filter_map(|(index, candidate)| score(needle, candidate).map(|score| (index, score)))
        .max_by_key(|&(index, score)| (score, Reverse(index)))
        .map(|(index, _)| index)
}

/// The score of one prompt row: the better of its title and its detail.
///
/// The two texts are scored separately rather than concatenated, because the
/// detail is a second place to look, not more title.  A row with no detail is
/// scored on its title alone; an empty query matches it with score zero.
fn score_candidate(query: &str, candidate: &Candidate<'_>) -> Option<i32> {
    let title = score(query, candidate.title);
    let detail = if candidate.detail.is_empty() {
        None
    } else {
        score(query, candidate.detail)
    };
    title.max(detail)
}

/// The order a ranking uses: score first, then the caller's order.
fn better(left: &Match, right: &Match) -> Ordering {
    right
        .score
        .cmp(&left.score)
        .then_with(|| left.index.cmp(&right.index))
}

/// The best `limit` candidates for `query`, in ranking order.
///
/// The result contains at most `limit` rows; a zero limit is an empty answer.
/// Ties keep the input order, which makes an empty query return the first
/// `limit` rows unchanged.  Selection is bounded: a hundred thousand matches
/// are partitioned around the limit rather than fully sorted, so the work is
/// proportional to the candidates plus `limit log limit`, not to a full sort.
#[must_use]
pub fn rank(query: &str, candidates: &[Candidate<'_>], limit: usize) -> Vec<Match> {
    if limit == 0 || candidates.is_empty() {
        return Vec::new();
    }

    let mut matches: Vec<Match> = candidates
        .iter()
        .enumerate()
        .filter_map(|(index, candidate)| {
            score_candidate(query, candidate).map(|score| Match { index, score })
        })
        .collect();

    if matches.len() > limit {
        // The comparator is total (score, then input index), so the first
        // `limit` entries after this partition are exactly the best rows even
        // when many candidates tie.
        matches.select_nth_unstable_by(limit, better);
        matches.truncate(limit);
    }
    matches.sort_unstable_by(better);
    matches
}

/// A request waiting for the debounce interval to pass.
///
/// The generation is the one [`Debouncer::request`] returned; a caller can use
/// it to drop an answer that arrived after a newer keystroke.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    /// The request's generation, increasing with every call to `request`.
    pub generation: u64,
    /// The query the request names.
    pub query: String,
}

/// A clockless trailing-edge debouncer.
///
/// A caller supplies monotonic timestamps (milliseconds from any origin) and
/// the debouncer says when the latest request is due.  It never sleeps and owns
/// no timer, which is what keeps it testable and keeps the host's event loop in
/// charge of waiting:
///
/// ```
/// use std::time::Duration;
/// use navigisto_prompt_rank::Debouncer;
///
/// let mut debouncer = Debouncer::new(Duration::from_millis(25));
/// debouncer.request(Duration::ZERO, "f");
/// debouncer.request(Duration::from_millis(10), "fi");
/// assert!(debouncer.take_due(Duration::from_millis(30)).is_none());
/// let due = debouncer
///     .take_due(Duration::from_millis(35))
///     .expect("the latest request is due after the quiet interval");
/// assert_eq!(due.query, "fi");
/// ```
#[derive(Clone, Debug)]
pub struct Debouncer {
    delay: Duration,
    pending: Option<Pending>,
    generation: u64,
}

/// The one request a debouncer is holding.
#[derive(Clone, Debug)]
struct Pending {
    due: Duration,
    request: Request,
}

impl Debouncer {
    /// A debouncer whose request becomes due `delay` after the last call.
    #[must_use]
    pub fn new(delay: Duration) -> Self {
        Self {
            delay,
            pending: None,
            generation: 0,
        }
    }

    /// The quiet interval this debouncer waits for.
    #[must_use]
    pub fn delay(&self) -> Duration {
        self.delay
    }

    /// The generation of the latest request, or zero before the first one.
    #[must_use]
    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// Replace the pending request with `query`, due `delay` after `now`.
    ///
    /// Each call supersedes the previous request and returns a new generation;
    /// the returned value is what a caller compares before applying an answer.
    pub fn request(&mut self, now: Duration, query: impl Into<String>) -> u64 {
        self.generation = self.generation.wrapping_add(1);
        self.pending = Some(Pending {
            due: now.saturating_add(self.delay),
            request: Request {
                generation: self.generation,
                query: query.into(),
            },
        });
        self.generation
    }

    /// Take the pending request when `now` has reached its due time.
    ///
    /// A request stays pending before then, so a later call with a newer
    /// timestamp can still take it.  A debouncer with nothing pending answers
    /// [`None`].
    pub fn take_due(&mut self, now: Duration) -> Option<Request> {
        if self
            .pending
            .as_ref()
            .is_some_and(|pending| now >= pending.due)
        {
            self.pending.take().map(|pending| pending.request)
        } else {
            None
        }
    }

    /// Take the pending request now, whatever the clock says.
    ///
    /// This is what a caller uses when the prompt closes before the interval
    /// elapsed: there is no later keystroke to wait for, so the last query is
    /// applied immediately.
    pub fn flush(&mut self) -> Option<Request> {
        self.pending.take().map(|pending| pending.request)
    }

    /// Whether a request is waiting for its interval.
    #[must_use]
    pub fn is_pending(&self) -> bool {
        self.pending.is_some()
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::{Candidate, Debouncer, best, rank, score};

    #[test]
    fn an_empty_query_is_not_a_filter() {
        assert_eq!(score("", "Firefox"), Some(0));
        assert_eq!(score("", ""), Some(0));
        assert_eq!(best("", &["Files", "Firefox"]), Some(0));
        assert_eq!(best("", &[]), None);
    }

    #[test]
    fn case_is_ignored() {
        assert_eq!(score("FIRE", "firefox"), score("fire", "firefox"));
    }

    #[test]
    fn a_word_start_scores_better_than_a_middle_match() {
        assert!(score("f", "firefox") > score("f", "afire"));
    }

    #[test]
    fn consecutive_characters_score_better_than_scattered_ones() {
        assert!(score("abc", "xabc") > score("abc", "xaxbxc"));
    }

    #[test]
    fn a_missing_character_is_no_match() {
        assert_eq!(score("fire", "ffx"), None);
        assert_eq!(best("zzz", &["Files", "Firefox"]), None);
    }

    #[test]
    fn best_keeps_the_earlier_candidate_on_a_tie() {
        assert_eq!(best("f", &["afire", "afire"]), Some(0));
    }

    #[test]
    fn score_keeps_the_ported_values() {
        // These are the original hittir scorer's values, not merely a property
        // such as "word starts win".  A refactor that changes the formula is a
        // different ranker, even if it still satisfies the examples above.
        assert_eq!(score("f", "firefox"), Some(24));
        assert_eq!(score("fire", "firefox"), Some(78));
        assert_eq!(score("ffx", "Firefox"), Some(44));
    }

    #[test]
    fn rank_orders_by_score_then_by_input_order() {
        let candidates = [
            Candidate::new("middle", "afire", ""),
            Candidate::new("start", "firefox", ""),
            Candidate::new("same", "firefox", ""),
        ];
        let ranked = rank("f", &candidates, 3);
        assert_eq!(
            ranked.iter().map(|row| row.index).collect::<Vec<_>>(),
            vec![1, 2, 0],
            "the word starts come first, and the tie keeps input order"
        );
        assert!(ranked[0].score > ranked[2].score);
    }

    #[test]
    fn rank_uses_the_detail_when_the_title_does_not_match() {
        let candidates = [
            Candidate::new("detail", "Docs", "codeberg documentation"),
            Candidate::new("none", "Other", ""),
        ];
        let ranked = rank("codeberg", &candidates, 1);
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].index, 0);
        assert_eq!(
            ranked[0].score,
            score("codeberg", "codeberg documentation").expect("the detail matches")
        );
    }

    #[test]
    fn rank_keeps_input_order_for_a_tie_at_the_limit_boundary() {
        let candidates: Vec<Candidate<'_>> = (0..100)
            .map(|_| Candidate::new("same", "firefox", ""))
            .collect();
        let ranked = rank("f", &candidates, 10);
        assert_eq!(
            ranked.iter().map(|row| row.index).collect::<Vec<_>>(),
            (0..10).collect::<Vec<_>>(),
            "the partition and the sort must both keep the earliest tied rows"
        );
    }

    #[test]
    fn rank_limits_without_losing_the_best_rows() {
        let candidates: Vec<Candidate<'_>> = (0..100)
            .map(|index| {
                if index == 37 {
                    Candidate::new("answer", "target", "")
                } else {
                    Candidate::new("other", "unrelated", "")
                }
            })
            .collect();
        let ranked = rank("target", &candidates, 1);
        assert_eq!(ranked.len(), 1);
        assert_eq!(ranked[0].index, 37);
    }

    #[test]
    fn an_empty_query_returns_the_first_rows_in_input_order() {
        let candidates = [
            Candidate::new("one", "One", ""),
            Candidate::new("two", "Two", ""),
            Candidate::new("three", "Three", ""),
        ];
        let ranked = rank("", &candidates, 2);
        assert_eq!(
            ranked.iter().map(|row| row.index).collect::<Vec<_>>(),
            vec![0, 1]
        );
        assert_eq!(
            rank("", &candidates, 0),
            Vec::new(),
            "a zero limit is an empty answer, not an unbounded one"
        );
    }

    #[test]
    fn a_debouncer_fires_only_after_the_quiet_interval() {
        let mut debouncer = Debouncer::new(Duration::from_millis(25));
        debouncer.request(Duration::ZERO, "f");
        assert!(debouncer.is_pending(), "the request is pending");
        assert_eq!(debouncer.take_due(Duration::from_millis(24)), None);
        assert_eq!(
            debouncer
                .take_due(Duration::from_millis(25))
                .expect("the interval elapsed")
                .query,
            "f"
        );
        assert!(
            !debouncer.is_pending(),
            "a taken request is no longer pending"
        );
    }

    #[test]
    fn a_rapid_keystroke_supersedes_the_pending_query() {
        let mut debouncer = Debouncer::new(Duration::from_millis(25));
        let first = debouncer.request(Duration::ZERO, "f");
        let second = debouncer.request(Duration::from_millis(10), "fi");
        assert!(second > first, "each request gets a newer generation");
        assert_eq!(debouncer.take_due(Duration::from_millis(30)), None);
        let due = debouncer
            .take_due(Duration::from_millis(35))
            .expect("the newer request is due after its own interval");
        assert_eq!(due.generation, second);
        assert_eq!(due.query, "fi");
    }

    #[test]
    fn flush_takes_the_pending_request_early() {
        let mut debouncer = Debouncer::new(Duration::from_millis(50));
        assert_eq!(debouncer.flush(), None);
        debouncer.request(Duration::ZERO, "now");
        assert_eq!(debouncer.flush().expect("the pending request").query, "now");
        assert_eq!(debouncer.flush(), None);
    }
}
