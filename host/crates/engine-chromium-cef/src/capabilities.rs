// anansi-engine-chromium-cef -- the adapter's answers to Section 3.6's matrix.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What this Chromium adapter can do, row by row, and where the proof lives.
//!
//! [`section36`] is the audit `anansi --capabilities` prints.  It is deliberately
//! wider than [`EngineCapabilities`]: that type is the view seam's narrow list, while
//! Section 3.6 also names the control plane's downloads, permissions, print and
//! devtools (README.org, Section 3.1).  A row that maps to a view capability still
//! reads its answer from [`engine_capabilities`], so the two reports cannot drift.
//!
//! This module is compiled without the `cef-runtime` feature on purpose: a report
//! must be able to say what the adapter declares even when the distribution is
//! absent.  `--engines` and [`section36`] answer different questions -- whether this
//! binary can drive Chromium, and what the adapter would ask of it -- and both
//! answers are useful when the other is "no".

use anansi_view::{EngineCapabilities, EngineCapability, Section36, Support};

/// One Section 3.6 row's answer, with the check that supports it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Answer {
    /// The row this answer is for.
    pub row: Section36,
    /// Yes, negotiated, or no with a reason.
    pub support: Support,
    /// The test, probe or absent path behind the answer.
    pub evidence: &'static str,
}

/// Every Section 3.6 row, in the table's order.
#[must_use]
pub fn section36() -> [Answer; Section36::ALL.len()] {
    Section36::ALL.map(answer)
}

/// This adapter's answer to one row.
#[must_use]
pub fn answer(row: Section36) -> Answer {
    match row {
        Section36::CreateDestroyView => Answer {
            row,
            support: Support::Yes,
            evidence: "the conformance check attaches a view and destroys it; the windowed proof opens and closes a pane",
        },
        Section36::NavigateReloadStopBackForward => Answer {
            row,
            // Negotiated, not no: the browser's back and forward are the session's
            // visit tree (Section 4.5).  The core moves the buffer's cursor and
            // navigates every pane to that visit's URL, so the adapter has no back
            // or forward call and needs none.  An engine history kept beside Guile's
            // tree would be a second writer of the same state (invariant 2), which
            // is why the table's row is answered with a condition and not a gap.
            support: Support::Negotiated {
                reason: "back and forward are the session's visit tree, not the engine's history list: the core moves the buffer's cursor and navigates every pane to that visit's URL, so the adapter has no back or forward call and needs none",
            },
            evidence: "navigate, reload and stop are in the conformance suite; back and forward are the core's, and the session test 'back and forward walk the tree, and forward takes the newest branch' drives both",
        },
        Section36::UrlTitleLoadEvents => Answer {
            row,
            support: Support::Yes,
            evidence: "the conformance check and the windowed proof read URL, title and load events from a real page",
        },
        Section36::EvaluatePreloadScripts => Answer {
            row,
            support: Support::No {
                reason: "evaluate is implemented and tested, but a document-start preload has no adapter path: a content rule whose when is document-start is refused before anything is applied",
            },
            evidence: "the probe and the conformance suite evaluate a script; a document-start rule is refused with capability-missing and content as the reason (ADR-059), and the host test a_document_start_content_rule_is_refused_by_name asserts it",
        },
        Section36::InjectCss => Answer {
            row,
            support: Support::Yes,
            evidence: "the M6-05 content check inserts a style sheet in a real page, reads its computed effect and removes it",
        },
        Section36::FindWithMatchCount => Answer {
            row,
            support: Support::Yes,
            evidence: "the conformance find check requires the page's match count and active match",
        },
        Section36::ZoomViewportScale => Answer {
            row,
            support: Support::Yes,
            evidence: "the conformance check sets a zoom factor; attach, resize and frames carry the rectangle and scale",
        },
        Section36::RequestBlockingHeaderRewrite => Answer {
            row,
            support: Support::Yes,
            evidence: "the M6-01 check stops an image before its listener sees it and proves a headers rule sets its pair on a navigation request and replaces the page's own value exactly once; upgrade and redirect are the same handler's other actions, decoded and tested by the policy suite",
        },
        Section36::Downloads => Answer {
            row,
            support: Support::Yes,
            evidence: "the M6-01 real check downloads a page's bytes into the chosen directory, keeps the page's path separators out of the name, gives a second download its own file instead of overwriting the first, and cancels a slow transfer while it is still running",
        },
        Section36::Permissions => Answer {
            row,
            support: Support::No {
                reason: "the adapter installs no permission handler, so media, geolocation and notification requests are neither shown nor decided",
            },
            evidence: "no permission handler exists; `M-x permission-decision` still stores the decision and reports the engine's sentence, and the permission command's capability-missing refusal is tested by the_three_operations_this_engine_lacks_refuse_by_name",
        },
        Section36::CookiesStorageProxy => Answer {
            row,
            support: Support::Yes,
            evidence: "the M6-01 real check clears 2 cookies, 2 local-storage keys, 1 cache entry and 1 worker, and reaches a page through SOCKS5",
        },
        Section36::PrintPdfScreenshot => Answer {
            row,
            support: Support::Yes,
            evidence: "the M6-01 real check and the host's save-page check print a loaded page to a PDF that starts with %PDF-, and save the painted frame as a 24-bit BMP with the view's size and more than one colour",
        },
        Section36::Devtools => Answer {
            row,
            support: Support::No {
                reason: "the adapter opens no DevTools window and exposes no inspector endpoint",
            },
            evidence: "no devtools method exists; `M-x devtools` sends view.command devtools and the host answers capability-missing with devtools as the reason, tested by the_three_operations_this_engine_lacks_refuse_by_name and the core's capabilities suite",
        },
        Section36::AccessibilityTree => Answer {
            row,
            support: Support::No {
                reason: "this adapter does not export the page's accessibility tree yet",
            },
            evidence: "declared no in EngineCapabilities, and no export path exists; `M-x accessibility-tree` sends view.command accessibility-tree and the host answers capability-missing with accessibility-tree as the reason, tested by the_three_operations_this_engine_lacks_refuse_by_name and the core's capabilities suite",
        },
    }
}

/// The view-contract capability set this adapter declares.
///
/// It is a free function so that a test and the `Engine` implementation ask the
/// same table, and so the report can name it without a bootstrapped CEF engine.
#[must_use]
pub fn engine_capabilities() -> EngineCapabilities {
    EngineCapabilities::declare(|capability| match capability {
        EngineCapability::Navigate
        | EngineCapability::Reload
        | EngineCapability::Stop
        | EngineCapability::Zoom
        | EngineCapability::Evaluate
        | EngineCapability::Find
        | EngineCapability::ForwardedInput
        | EngineCapability::Frames => Support::Yes,
        EngineCapability::Preload => Support::No {
            reason: "a document-start preload has no adapter path: a content rule whose when is \
                     document-start is refused before anything is applied",
        },
        EngineCapability::Video => Support::Negotiated {
            reason: "OSR playback exists, but the codecs are the pinned distribution's and \
                     the pacing is the host's compositor",
        },
        EngineCapability::AccessibilityTree => Support::No {
            reason: "this adapter does not export the page's accessibility tree yet",
        },
        EngineCapability::Permissions => Support::No {
            reason: "the adapter installs no permission handler yet, so a page's request is \
                     neither shown nor decided",
        },
        EngineCapability::Devtools => Support::No {
            reason: "the adapter opens no DevTools window and exposes no inspector endpoint",
        },
        EngineCapability::Proxy => Support::Yes,
        EngineCapability::Storage => Support::Yes,
    })
}

/// The Section 3.6 row that a view-contract capability belongs to, when it has one.
///
/// A row can cover more than one capability, which is why the answer is a row and
/// not the other way around.  `None` is a capability the table's prose covers
/// without naming a row of its own.
#[must_use]
pub const fn row_for(capability: EngineCapability) -> Option<Section36> {
    match capability {
        EngineCapability::Find => Some(Section36::FindWithMatchCount),
        EngineCapability::Zoom => Some(Section36::ZoomViewportScale),
        EngineCapability::AccessibilityTree => Some(Section36::AccessibilityTree),
        EngineCapability::Permissions => Some(Section36::Permissions),
        EngineCapability::Devtools => Some(Section36::Devtools),
        EngineCapability::Preload => Some(Section36::EvaluatePreloadScripts),
        EngineCapability::Proxy | EngineCapability::Storage => Some(Section36::CookiesStorageProxy),
        EngineCapability::Navigate
        | EngineCapability::Reload
        | EngineCapability::Stop
        | EngineCapability::Evaluate
        | EngineCapability::ForwardedInput
        | EngineCapability::Frames
        | EngineCapability::Video => None,
    }
}

#[cfg(test)]
mod tests {
    use super::{answer, engine_capabilities, row_for, section36};
    use anansi_view::{EngineCapability, Section36, Support};

    /// One concrete assertion per row, so a new row cannot be added without a test.
    macro_rules! each_row {
        ($($test:ident => $row:ident, $state:literal;)*) => {
            $(
                #[test]
                fn $test() {
                    let answer = answer(Section36::$row);
                    assert_eq!(answer.row, Section36::$row);
                    assert_eq!(
                        answer.support.state(),
                        $state,
                        "{} must answer {}",
                        Section36::$row,
                        $state
                    );
                    assert!(
                        !answer.evidence.is_empty(),
                        "{} must name its evidence",
                        Section36::$row
                    );
                    if !matches!(answer.support, Support::Yes) {
                        assert!(
                            answer.support.reason().is_some_and(|reason| !reason.is_empty()),
                            "{} must say what is missing",
                            Section36::$row
                        );
                    }
                }
            )*
        };
    }

    each_row! {
        create_destroy_view_is_implemented => CreateDestroyView, "yes";
        navigate_reload_stop_back_forward_is_negotiated => NavigateReloadStopBackForward, "negotiated";
        url_title_load_events_are_implemented => UrlTitleLoadEvents, "yes";
        evaluate_preload_scripts_names_the_gap => EvaluatePreloadScripts, "no";
        inject_css_is_implemented => InjectCss, "yes";
        find_with_match_count_is_implemented => FindWithMatchCount, "yes";
        zoom_viewport_scale_is_implemented => ZoomViewportScale, "yes";
        request_blocking_header_rewrite_is_implemented => RequestBlockingHeaderRewrite, "yes";
        downloads_is_implemented => Downloads, "yes";
        permissions_is_named => Permissions, "no";
        cookies_storage_proxy_is_implemented => CookiesStorageProxy, "yes";
        print_pdf_screenshot_is_implemented => PrintPdfScreenshot, "yes";
        devtools_is_named => Devtools, "no";
        accessibility_tree_is_named => AccessibilityTree, "no";
    }

    #[test]
    fn every_row_has_exactly_one_answer_in_table_order() {
        let answers = section36();
        assert_eq!(answers.len(), Section36::ALL.len());
        for (answer, row) in answers.iter().zip(Section36::ALL) {
            assert_eq!(answer.row, row);
        }
    }

    #[test]
    fn the_view_contract_does_not_claim_a_row_the_matrix_calls_missing() {
        let capabilities = engine_capabilities();
        for capability in EngineCapability::ALL {
            let Some(row) = row_for(capability) else {
                continue;
            };
            let advertised = capabilities.support(capability);
            let audited = answer(row).support;
            if matches!(advertised, Support::Yes) {
                assert!(
                    !matches!(audited, Support::No { .. }),
                    "{capability} is advertised but {row} is missing"
                );
            }
            if matches!(advertised, Support::No { .. }) {
                assert!(
                    matches!(audited, Support::No { .. }),
                    "{capability} is absent but {row} claims it"
                );
            }
        }
    }
}
