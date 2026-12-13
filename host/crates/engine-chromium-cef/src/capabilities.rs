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
            support: Support::No {
                reason: "the adapter navigates, reloads and stops a view, but has no back or forward call; the core walks its own history by navigating the URL it holds",
            },
            evidence: "navigate, reload and stop are in the conformance suite; no engine back or forward method exists",
        },
        Section36::UrlTitleLoadEvents => Answer {
            row,
            support: Support::Yes,
            evidence: "the conformance check and the windowed proof read URL, title and load events from a real page",
        },
        Section36::EvaluatePreloadScripts => Answer {
            row,
            support: Support::No {
                reason: "evaluate is implemented and tested, but a document-start preload script has no adapter path",
            },
            evidence: "the probe and the conformance suite evaluate a script; no preload check exists",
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
            support: Support::No {
                reason: "block, upgrade and redirect rules are installed and a real subresource check passes, but no rule or adapter path rewrites a header",
            },
            evidence: "the M6-01 blocklist check stops an image before its listener sees it; no header-rewrite check can run",
        },
        Section36::Downloads => Answer {
            row,
            support: Support::Negotiated {
                reason: "the download handler reports progress and the adapter can cancel a transfer, but the pinned-CEF download path has no release check",
            },
            evidence: "the handler is in the adapter; only the scripted double has a download test",
        },
        Section36::Permissions => Answer {
            row,
            support: Support::No {
                reason: "the adapter installs no permission handler, so media, geolocation and notification requests are neither shown nor decided",
            },
            evidence: "no permission handler or check exists",
        },
        Section36::CookiesStorageProxy => Answer {
            row,
            support: Support::Yes,
            evidence: "the M6-01 real check clears 2 cookies, 2 local-storage keys, 1 cache entry and 1 worker, and reaches a page through SOCKS5",
        },
        Section36::PrintPdfScreenshot => Answer {
            row,
            support: Support::No {
                reason: "the adapter presents frames but has no print, PDF or saved-screenshot command",
            },
            evidence: "no print or capture method exists; a presented frame is not a saved capture",
        },
        Section36::Devtools => Answer {
            row,
            support: Support::No {
                reason: "the adapter opens no DevTools window and exposes no inspector endpoint",
            },
            evidence: "no devtools method or check exists",
        },
        Section36::AccessibilityTree => Answer {
            row,
            support: Support::No {
                reason: "this adapter does not export the page's accessibility tree yet",
            },
            evidence: "declared no in EngineCapabilities; no export path exists",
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
        EngineCapability::Video => Support::Negotiated {
            reason: "OSR playback exists, but the codecs are the pinned distribution's and \
                     the pacing is the host's compositor",
        },
        EngineCapability::AccessibilityTree => Support::No {
            reason: "this adapter does not export the page's accessibility tree yet",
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
        navigate_reload_stop_back_forward_is_named => NavigateReloadStopBackForward, "no";
        url_title_load_events_are_implemented => UrlTitleLoadEvents, "yes";
        evaluate_preload_scripts_names_the_gap => EvaluatePreloadScripts, "no";
        inject_css_is_implemented => InjectCss, "yes";
        find_with_match_count_is_implemented => FindWithMatchCount, "yes";
        zoom_viewport_scale_is_implemented => ZoomViewportScale, "yes";
        request_blocking_header_rewrite_names_the_gap => RequestBlockingHeaderRewrite, "no";
        downloads_is_negotiated => Downloads, "negotiated";
        permissions_is_named => Permissions, "no";
        cookies_storage_proxy_is_implemented => CookiesStorageProxy, "yes";
        print_pdf_screenshot_is_named => PrintPdfScreenshot, "no";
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
