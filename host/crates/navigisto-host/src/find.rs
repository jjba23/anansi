// navigisto-host -- the find a page runs for itself, when no engine can do it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The content-script find: one script, one parser, no engine in between (M2-04).
//!
//! A find is native when the engine can do it -- Chromium's own find, and the scripted
//! double's -- but two cases need a script inside the page:
//!
//! - a *regular-expression* search.  No engine's native find takes one: Chromium's is
//!   literal text, as WebKit's and Servo's are (README.org, Section 3.6), so a host that
//!   offers one searches with a script rather than pretending the engine can.
//! - an engine that cannot find at all but *can* evaluate a script.  The capability is
//!   asked for by name ([`navigisto_view::EngineCapability::Evaluate`]) before the host
//!   offers the degradation, and the refusal when neither is there is a named capability,
//!   never a silent no-op (invariant 6).
//!
//! This module is engine-neutral host code: it knows a page and the wire's two numbers,
//! and nothing about which engine is rendering.  The script runs *inside* the page, so it
//! is also the only place in the host that knows a document exists -- and it only counts
//! and highlights text.  **It must not mutate the DOM**: no wrapping a match in a
//! `<mark>`, no attribute, no stylesheet.  Wrapping is what breaks a page's own script
//! and its own selection, and a find that changed the page it was asked to search would
//! be a find that searched something else the second time.
//!
//! # One line, one answer
//!
//! The script travels inside one IPC line, so it is a single-line expression with no
//! newline in it.  Its value is the report -- `{"matches":n,"active":k}` as a *string*,
//! because [`navigisto_view::Engine::evaluate`] hands back text -- and
//! [`parse_answer`] is the only reader of that shape, so a page that answers something
//! else is a sentence the core can show instead of a panic.
//!
//! # The state a repeated search needs
//!
//! A find bar's next search is the same query again, so the page has to remember where it
//! was: the script keeps the query, its flags, the count and the active ordinal on
//! `window.__navigistoFind`, and a repeated search of the same text moves one match forward
//! (wrapping) or one match back (wrapping).  A search for different text starts at the
//! first match or, backwards, at the last one.

use serde_json::Value;

/// The script that searches the page for `query` and reports what it found.
///
/// It walks the page's text nodes with a `TreeWalker`, keeps every match as a `Range`, and
/// answers `JSON.stringify({matches: n, active: k})`.  `regex` compiles the query with
/// `new RegExp(query, "g")` (plus `i` when the search ignores case) instead of comparing
/// literal text; otherwise the comparison is `String.prototype.indexOf`, which is what
/// makes "non-overlapping occurrences" a fact about the script rather than a hope.
///
/// A repeated search of the same text and flags advances `forward ? active % matches + 1`
/// or, backwards, `active === 1 ? matches : active - 1`; a search for anything else starts
/// at `1` going forward and at `matches` going backwards.  The active match is scrolled
/// into the middle of the viewport with the `Range`'s own bounding box, and every match is
/// shown through the Custom Highlight API when the browser has it (`CSS.highlights` and
/// `Highlight`), registered under `navigisto-find` so a later search replaces the previous
/// one's highlight instead of drawing both.  The DOM is not touched: no element is
/// wrapped, no attribute is written, which is why a second search finds the same page as
/// the first.
///
/// It answers `{"matches":0,"active":0}` -- and clears the remembered state -- for an empty
/// query and for a page it cannot search, and it never throws: a script error would reach
/// the host as an engine refusal for a page that is simply empty, and the contract's answer
/// for "nothing to search" is a count of zero.
///
/// The query is embedded with [`serde_json::to_string`], because a JSON string literal is a
/// JavaScript string literal and a hand-rolled escaper would be a quoting bug waiting for a
/// query with a quote in it; the three flags are `true`/`false` literals.
#[must_use]
pub fn content_script(query: &str, forward: bool, match_case: bool, regex: bool) -> String {
    // A string always has a JSON spelling -- it is one of the types JSON cannot fail to
    // represent -- so the fallback below is unreachable and is there to keep this
    // function's signature free of a `Result` for an error that cannot happen.
    let query = serde_json::to_string(query).unwrap_or_else(|_| String::from("\"\""));
    let mut script = format!(
        "(function(){{var query={query},forward={forward},matchCase={match_case},regex={regex},nothing={{\"matches\":0,\"active\":0}};try{{"
    );
    script.push_str(concat!(
        // A stopped find is a clear: it forgets the state and the highlight, so the next
        // search of the same text starts at the beginning instead of advancing from a
        // match nobody is looking at any more.
        "if(!query){window.__navigistoFind=null;",
        "if(window.CSS&&CSS.highlights){CSS.highlights.delete('navigisto-find')}",
        "return JSON.stringify(nothing)}",
        // A page with no document is a page with no text.  It is not an error: the find
        // was accepted and the answer is that there is nothing to count.
        "if(typeof document==='undefined'||!document.body){return JSON.stringify(nothing)}",
        "var walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT),",
        "nodes=[],found=[],i,j;",
        "while(walker.nextNode()){nodes.push(walker.currentNode)}",
        // One pass per text node, in document order, so the ordinals and the ranges agree
        // with the order a person sees on the page.
        "for(i=0;i<nodes.length;i++){",
        "var text=nodes[i].nodeValue||'',starts=[],at=0;",
        "if(regex){",
        "var expression=new RegExp(query,matchCase?'g':'gi'),match;",
        "while((match=expression.exec(text))!==null){",
        // A pattern that can match the empty string would otherwise never advance, and a
        // zero-width "match" is not text anybody can be shown or scrolled to.
        "if(match[0].length===0){expression.lastIndex++}",
        "else{starts.push([match.index,match[0].length])}}}",
        "else{",
        "var haystack=matchCase?text:text.toLowerCase(),needle=matchCase?query:query.toLowerCase();",
        "at=haystack.indexOf(needle);",
        "while(at!==-1){starts.push([at,needle.length]);",
        "at=haystack.indexOf(needle,at+needle.length)}}",
        "for(j=0;j<starts.length;j++){",
        "var range=document.createRange();",
        "range.setStart(nodes[i],starts[j][0]);",
        "range.setEnd(nodes[i],starts[j][0]+starts[j][1]);",
        "found.push(range)}}",
        // The remembered search decides whether this is a move or a new search.  The flags
        // are part of the identity: the same text with a different case rule is a
        // different question.
        "var previous=window.__navigistoFind,",
        "same=previous&&previous.query===query&&previous.matchCase===matchCase&&previous.regex===regex,",
        "matches=found.length,active=0;",
        "if(matches>0){",
        "active=same&&previous.active>0?",
        "(forward?previous.active%matches+1:(previous.active===1?matches:previous.active-1))",
        ":(forward?1:matches);",
        "var box=found[active-1].getBoundingClientRect();",
        "window.scrollBy(0,box.top-(window.innerHeight||0)/2)}",
        "window.__navigistoFind={query:query,matchCase:matchCase,",
        "regex:regex,matches:matches,active:active};",
        // The Custom Highlight API draws a range without touching the document, which is
        // the whole reason it is used here and the reason a browser without it still gets
        // a scrolled-to match and a correct count.
        "if(window.CSS&&CSS.highlights&&typeof Highlight==='function'){",
        "var highlight=new Highlight();",
        "for(j=0;j<found.length;j++){highlight.add(found[j])}",
        "CSS.highlights.set('navigisto-find',highlight)}",
        "return JSON.stringify({matches:matches,active:active})",
        // Anything the page's own environment threw -- a detached document, a CSP that
        // refused the RegExp -- is still an answer of "nothing found", which is a count and
        // not a crash on the frame clock.
        "}catch(error){window.__navigistoFind=null;",
        "return JSON.stringify(nothing)}})()"
    ));
    script
}

/// The two numbers a page's find script answered, as `(matches, active)`.
///
/// The shape is the one [`content_script`] produces: a JSON object with `matches` and
/// `active`, both whole numbers, `active` one-based and `0` when the page is on no match.
///
/// # Errors
///
/// The sentence the host reports when the page answered something else -- not JSON, no
/// `matches` or `active` field, a number that is negative or fractional, or an `active`
/// past `matches` (which is a page claiming a match it does not have).  The sentence quotes
/// what the page answered, because "the find script is broken" without the answer in it is
/// a report nobody can act on.
pub fn parse_answer(answer: &str) -> Result<(u32, u32), String> {
    let report: Value = serde_json::from_str(answer.trim()).map_err(|error| {
        format!(
            "the page's find script answered {answer:?}, which is not the JSON report {{\"matches\":n,\"active\":k}} the host asked for: {error}"
        )
    })?;
    let matches = whole(&report, "matches", answer)?;
    let active = whole(&report, "active", answer)?;
    if active > matches {
        return Err(format!(
            "the page's find script answered {answer:?}: it reports {active} as the active match of {matches}, and an active ordinal is never past the count"
        ));
    }
    Ok((matches, active))
}

/// One field of a script's report, as a whole number of at least zero.
fn whole(report: &Value, field: &str, answer: &str) -> Result<u32, String> {
    let number = report.get(field).and_then(Value::as_u64).ok_or_else(|| {
        format!(
            "the page's find script answered {answer:?}, which has no {field} as a whole number of zero or more"
        )
    })?;
    u32::try_from(number).map_err(|_| {
        format!(
            "the page's find script answered {answer:?}, whose {field} of {number} is larger than a find count can be"
        )
    })
}
