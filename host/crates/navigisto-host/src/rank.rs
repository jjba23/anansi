// navigisto-host -- the prompt.rank method.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The host's answer to `prompt.rank` (README.org, Sections 5.3 and 7.3; task
//! M2-02).
//!
//! The core owns prompt *sources* and *actions*.  When a source is too large to
//! filter in Scheme, the core sends the candidates it has to the host's scorer
//! and receives the best `limit` row ids back; the host never invents a row, an
//! action or a preview.  The inline path is for a source whose rows fit one
//! line ([`MAX_ROWS`] is its count bound, the line its byte bound); a larger
//! source belongs to the host index (M4-03).  Ranking is pure and synchronous,
//! so a request is answered from the rows it carried and the host keeps no
//! state between calls.
//!
//! # Wire shape
//!
//! ```json
//! {"id":51,"method":"prompt.rank","params":{
//!   "query":"code",
//!   "limit":2,
//!   "rows":[{"id":"b1","title":"Codeberg","detail":"a forge"},
//!           {"id":"b2","title":"Docs","detail":"codeberg documentation"}]}}
//! ```
//!
//! The answer is `{"rows":[{"id":"b1","score":77}]}` in ranking order.  A row
//! carries only its id and score: the core already holds the title, detail,
//! action and preview it sent, and a second copy on the way back would be a
//! second source of truth.
//!
//! # Refusals
//!
//! Bad parameters are `malformed`, with the field in `reason`: a query that is
//! not text, a limit outside `1..=1000`, more than [`MAX_ROWS`] inline rows, a
//! row without a non-empty id or a string title or detail, a row whose id
//! another row already uses.
//! Duplicate ids are refused because a prompt row's id is its identity across a
//! refresh and a mark; two rows sharing one would make the answer ambiguous.

use std::collections::BTreeSet;

use navigisto_ipc::{ErrorBody, ErrorKind};
use navigisto_prompt_rank::{Candidate, rank};
use serde_json::{Value, json};

/// The most candidate rows one *inline* request may carry.
///
/// The transport's one-mebibyte line bound is the real limit on what can
/// arrive; this is the second, explicit count bound so a peer cannot ask the
/// host to rank an unbounded array placed in a line that is otherwise legal.
/// It is a count, not a byte guarantee: row text still has to fit the line, and
/// the codec refuses the request if it does not.  The 100,000-row budget
/// belongs to the ranker itself; a source larger than one line belongs to the
/// host index (M4-03), whose rows never travel inline.
pub const MAX_ROWS: usize = 4_096;

/// The most rows one answer may return.
pub const MAX_LIMIT: u64 = 1_000;

/// The longest query the method accepts, in Unicode scalar values.
pub const MAX_QUERY_CHARS: usize = 4_096;

/// Rank the rows in a `prompt.rank` request.
///
/// # Errors
///
/// [`ErrorKind::Malformed`] when the params are not the shape the schema
/// declares: no object, a non-string query, a limit outside `1..=1000`, too
/// many rows, or a row whose id, title or detail is not text.  The refusal's
/// `reason` names the field.
pub fn rank_prompt(params: &Value) -> Result<Value, ErrorBody> {
    let object = params.as_object().ok_or_else(|| {
        malformed(
            "params",
            format!("prompt.rank's params are an object, not {params}"),
        )
    })?;

    let query = object.get("query").and_then(Value::as_str).ok_or_else(|| {
        malformed(
            "query",
            "prompt.rank's query is a string, and this request has none",
        )
    })?;
    if query.chars().count() > MAX_QUERY_CHARS {
        return Err(malformed(
            "query",
            format!(
                "prompt.rank's query is at most {MAX_QUERY_CHARS} characters, and this one is longer"
            ),
        ));
    }

    let limit = object.get("limit").and_then(Value::as_u64).ok_or_else(|| {
        malformed(
            "limit",
            "prompt.rank's limit is a whole number from 1 to 1000, and this request has none",
        )
    })?;
    if limit == 0 || limit > MAX_LIMIT {
        return Err(malformed(
            "limit",
            format!("prompt.rank's limit is from 1 to {MAX_LIMIT}, not {limit}"),
        ));
    }

    let rows = object
        .get("rows")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            malformed(
                "rows",
                "prompt.rank's rows are an array, and this request has none",
            )
        })?;
    if rows.len() > MAX_ROWS {
        return Err(malformed(
            "rows",
            format!(
                "prompt.rank ranks at most {MAX_ROWS} rows, and this request has {}",
                rows.len()
            ),
        ));
    }

    let mut candidates: Vec<Candidate<'_>> = Vec::with_capacity(rows.len());
    let mut seen: BTreeSet<&str> = BTreeSet::new();
    for (index, row) in rows.iter().enumerate() {
        let row = row.as_object().ok_or_else(|| {
            malformed(
                "rows",
                format!("prompt.rank's row {index} is an object, not {row}"),
            )
        })?;
        let id = text_field(row, "id", index, true)?;
        let title = text_field(row, "title", index, false)?;
        let detail = match row.get("detail") {
            None => "",
            Some(value) => value.as_str().ok_or_else(|| {
                malformed(
                    "rows",
                    format!("prompt.rank's row {index} detail is a string, not {value}"),
                )
            })?,
        };
        if !seen.insert(id) {
            return Err(malformed(
                "rows",
                format!("two prompt.rank rows share the id {id:?}"),
            ));
        }
        candidates.push(Candidate::new(id, title, detail));
    }

    let ranked = rank(query, &candidates, limit as usize);
    let rows: Vec<Value> = ranked
        .iter()
        .map(|row| {
            json!({
                "id": candidates[row.index].id,
                "score": row.score,
            })
        })
        .collect();
    Ok(json!({ "rows": rows }))
}

/// One row's text field, refusing a missing or wrongly-typed value.
fn text_field<'a>(
    row: &'a serde_json::Map<String, Value>,
    name: &str,
    index: usize,
    non_empty: bool,
) -> Result<&'a str, ErrorBody> {
    let value = row.get(name).and_then(Value::as_str).ok_or_else(|| {
        malformed(
            "rows",
            format!("prompt.rank's row {index} has no string {name}"),
        )
    })?;
    if non_empty && value.is_empty() {
        return Err(malformed(
            "rows",
            format!("prompt.rank's row {index} has an empty {name}"),
        ));
    }
    Ok(value)
}

/// A malformed-request refusal with the field in `reason`.
fn malformed(field: &str, message: impl Into<String>) -> ErrorBody {
    ErrorBody::new(ErrorKind::Malformed, message).with_reason(field)
}

#[cfg(test)]
mod tests {
    use std::path::Path;

    use serde_json::{Value, json};

    use super::{MAX_LIMIT, MAX_QUERY_CHARS, MAX_ROWS, rank_prompt};

    /// A file in the repository, from this crate's manifest directory.
    fn repository_file(relative: &str) -> String {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../..")
            .join(relative);
        std::fs::read_to_string(&path)
            .unwrap_or_else(|error| panic!("cannot read {}: {error}", path.display()))
    }

    #[test]
    fn ranks_rows_by_score_and_returns_only_ids_and_scores() {
        let answer = rank_prompt(&json!({
            "query": "code",
            "limit": 2,
            "rows": [
                {"id": "middle", "title": "decode"},
                {"id": "start", "title": "Codeberg", "detail": "a forge"},
                {"id": "detail", "title": "Forge", "detail": "codeberg"}
            ]
        }))
        .expect("a well-formed rank request is answered");
        let rows = answer["rows"].as_array().expect("rows are an array");
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["id"], "start");
        assert!(
            rows[0].get("title").is_none(),
            "the answer carries no copy of the row"
        );
        assert!(rows[0]["score"].is_i64());
        assert_eq!(rows[1]["id"], "detail");
    }

    #[test]
    fn an_empty_query_keeps_input_order_and_the_limit_applies() {
        let answer = rank_prompt(&json!({
            "query": "",
            "limit": 2,
            "rows": [
                {"id": "one", "title": "One"},
                {"id": "two", "title": "Two"},
                {"id": "three", "title": "Three"}
            ]
        }))
        .expect("an empty query is not a filter");
        assert_eq!(
            answer["rows"]
                .as_array()
                .expect("rows")
                .iter()
                .map(|row| row["id"].as_str().expect("an id"))
                .collect::<Vec<_>>(),
            vec!["one", "two"]
        );
    }

    #[test]
    fn the_protocol_fixture_is_what_the_handler_answers() {
        let fixture = repository_file("protocol/fixtures/valid-m2.jsonl");
        let messages: Vec<Value> = fixture
            .lines()
            .map(|line| serde_json::from_str(line).expect("the fixture is JSON"))
            .collect();
        let request = messages
            .iter()
            .find(|message| message["method"] == "prompt.rank")
            .expect("valid-m2.jsonl has a prompt.rank request");
        let response = messages
            .iter()
            .find(|message| message["id"] == request["id"] && message["ok"] == true)
            .expect("valid-m2.jsonl has an answer with the request's id");
        let answer = rank_prompt(&request["params"]).expect("the fixture request is well formed");
        assert_eq!(
            answer, response["value"],
            "valid-m2.jsonl must show the handler's actual answer, not a guess"
        );
    }

    #[test]
    fn the_schema_bounds_are_the_handler_bounds() {
        let schema: Value = serde_json::from_str(&repository_file("protocol/schema.json"))
            .expect("the protocol schema is JSON");
        let properties = &schema["$defs"]["methods"]["prompt.rank"]["params"]["properties"];
        assert_eq!(
            properties["limit"]["minimum"].as_u64(),
            Some(1),
            "the wire and the handler must refuse the same zero limit"
        );
        assert_eq!(
            properties["limit"]["maximum"].as_u64(),
            Some(MAX_LIMIT),
            "the limit bound is stated twice; a drift test keeps the copies equal"
        );
        assert_eq!(
            properties["rows"]["maxItems"].as_u64(),
            Some(MAX_ROWS as u64),
            "the row bound is stated twice; a drift test keeps the copies equal"
        );
        assert_eq!(
            properties["query"]["maxLength"].as_u64(),
            Some(MAX_QUERY_CHARS as u64),
            "the query bound is stated twice; a drift test keeps the copies equal"
        );
    }

    #[test]
    fn the_bounds_are_enforced_at_their_edges() {
        let overlong_query = "q".repeat(MAX_QUERY_CHARS + 1);
        let too_many_rows: Vec<Value> = (0..=MAX_ROWS)
            .map(|index| json!({"id": index.to_string(), "title": ""}))
            .collect();
        for (params, field) in [
            (
                json!({"query": overlong_query, "limit": 1, "rows": []}),
                "query",
            ),
            (
                json!({"query": "q", "limit": MAX_LIMIT + 1, "rows": []}),
                "limit",
            ),
            (
                json!({"query": "q", "limit": 1, "rows": too_many_rows}),
                "rows",
            ),
        ] {
            let refusal = rank_prompt(&params).expect_err("the edge is outside the bound");
            assert_eq!(refusal.reason.as_deref(), Some(field));
        }
    }

    #[test]
    fn no_matching_rows_is_an_empty_answer_not_an_error() {
        let answer = rank_prompt(&json!({
            "query": "zzz",
            "limit": 10,
            "rows": [{"id": "one", "title": "One"}]
        }))
        .expect("no match is still a valid ranking");
        assert_eq!(answer["rows"], json!([]));
    }

    #[test]
    fn malformed_requests_name_the_field() {
        for (params, field) in [
            (json!({}), "query"),
            (json!({"query": 4, "limit": 1, "rows": []}), "query"),
            (json!({"query": "q", "limit": 0, "rows": []}), "limit"),
            (json!({"query": "q", "limit": 1}), "rows"),
            (
                json!({"query": "q", "limit": 1, "rows": [{"id": "", "title": "x"}]}),
                "rows",
            ),
            (
                json!({"query": "q", "limit": 1, "rows": [{"id": "x"}]}),
                "rows",
            ),
            (
                json!({"query": "q", "limit": 1,
                       "rows": [{"id": "x", "title": "one", "detail": 4}]}),
                "rows",
            ),
            (
                json!({"query": "q", "limit": 1,
                       "rows": [{"id": "x", "title": "one"},
                                {"id": "x", "title": "two"}]}),
                "rows",
            ),
        ] {
            let refusal = rank_prompt(&params).expect_err("this request is malformed");
            assert_eq!(refusal.reason.as_deref(), Some(field), "for {params}");
            assert_eq!(refusal.kind, navigisto_ipc::ErrorKind::Malformed);
        }
    }
}
