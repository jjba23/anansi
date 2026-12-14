// anansi-engine-webkit -- the adapter's answers to Section 3.6's matrix.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What this WebKit adapter can do, row by row, and where the proof lives.
//!
//! [`section36`] is the audit `anansi --capabilities` prints, the same shape the
//! Chromium adapter answers (README.org, Section 3.6).  It is deliberately wider
//! than [`EngineCapabilities`]: that type is the view seam's narrow list, while
//! Section 3.6 also names the control plane's downloads, permissions, print and
//! devtools.  A row that maps to a view capability reads its answer from
//! [`engine_capabilities`], so the two reports cannot drift.
//!
//! This module is compiled without the `webkit-runtime` feature on purpose: a report
//! must be able to say what the adapter declares even when WebKitGTK is absent.
//! `--engines` and this audit answer different questions -- whether this binary can
//! drive WebKit, and what the adapter would ask of it -- and both are useful when the
//! other is "no".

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
            evidence: "the conformance check attaches a view and destroys it; every attach builds a WebKitWebView in a fixed-size minimized GTK window and destroy drops it",
        },
        Section36::NavigateReloadStopBackForward => Answer {
            row,
            // The same negotiation as Chromium: back and forward are the core's visit
            // tree (Section 4.5), so the adapter has no back/forward call and needs none.
            support: Support::Negotiated {
                reason: "back and forward are the session's visit tree, not the engine's history list: the core moves the buffer's cursor and navigates every pane to that visit's URL, so the adapter has no back or forward call and needs none",
            },
            evidence: "navigate, reload and stop are in the conformance suite and the adapter probe; back and forward are the core's, and the session test drives both",
        },
        Section36::UrlTitleLoadEvents => Answer {
            row,
            support: Support::Yes,
            evidence: "the conformance check and the probe read URL, title, load and failure events from a real WebKitWebView",
        },
        Section36::EvaluatePreloadScripts => Answer {
            row,
            support: Support::No {
                reason: "evaluate is implemented and tested, but a document-start preload has no adapter path: the host refuses a content rule whose when is document-start before any engine sees it (ADR-059)",
            },
            evidence: "the conformance suite and the probe evaluate a script; a document-start rule is refused with capability-missing and content as the reason, the same rule every engine meets",
        },
        Section36::InjectCss => Answer {
            row,
            support: Support::Yes,
            evidence: "the host injects a policy sheet through the adapter's evaluate path, and the probe appends a style element in a real page and reads the changed computed colour back",
        },
        Section36::FindWithMatchCount => Answer {
            row,
            support: Support::Yes,
            evidence: "the conformance find check requires the page's match count and active match through WebKitFindController's found-text signal, and a scroll keeps the count",
        },
        Section36::ZoomViewportScale => Answer {
            row,
            support: Support::Yes,
            evidence: "the probe sets a zoom factor through webkit_web_view_set_zoom_level; attach, resize and snapshots carry the rectangle and scale",
        },
        Section36::RequestBlockingHeaderRewrite => Answer {
            row,
            support: Support::Negotiated {
                reason: "block rules are applied through WebKitUserContentManager's WebKitUserContentFilter; upgrade, redirect and header rewrite have no content-filter action and are refused by name before anything is half-applied",
            },
            evidence: "the adapter saves a block filter and adds it to every view; a rule with action upgrade, redirect or headers is refused with the action named, tested in the crate's own suite",
        },
        Section36::Downloads => Answer {
            row,
            support: Support::Yes,
            evidence: "the adapter connects NetworkSession's download-started and WebKitDownload's decide-destination, received-data, finished and failed signals and reports DownloadUpdate rows; the probe downloads a real Content-Disposition attachment and reads the bytes back",
        },
        Section36::Permissions => Answer {
            row,
            support: Support::Negotiated {
                reason: "the adapter connects WebKitWebView's permission-request signal and resolves a queued request when apply_permission records a decision, but no real permission prompt has a test in this slice yet",
            },
            evidence: "the handler is installed and queues WebKitPermissionRequest objects for apply_permission; no real permission prompt is exercised by the probe yet, so the row is negotiated rather than yes",
        },
        Section36::CookiesStorageProxy => Answer {
            row,
            support: Support::Yes,
            evidence: "each view has its own WebKitNetworkSession (ephemeral, or under ANANSI_CACHE_DIR) so proxy settings are per view; clear-storage fetches the origin's data through WebKitWebsiteDataManager, removes it and answers the counts",
        },
        Section36::PrintPdfScreenshot => Answer {
            row,
            support: Support::Negotiated {
                reason: "a screenshot is the snapshotted page written as a 24-bit BMP; a PDF needs WebKit's print dialog and this adapter has no headless PDF writer",
            },
            evidence: "the probe writes a BMP screenshot of a real page and checks its header and size; save-page for kind pdf answers capability-missing with the reason naming WebKit's print dialog",
        },
        Section36::Devtools => Answer {
            row,
            support: Support::No {
                reason: "this adapter hosts no inspector window; WebKitWebInspector exists but the off-screen view here has no window to attach it to",
            },
            evidence: "declared no in EngineCapabilities and no open_devtools override; `M-x devtools` sends view.command devtools and the host answers capability-missing with devtools as the reason",
        },
        Section36::AccessibilityTree => Answer {
            row,
            support: Support::No {
                reason: "this adapter does not export the page's accessibility tree yet",
            },
            evidence: "declared no in EngineCapabilities and accessibility_tree keeps the contract's refusal; `M-x accessibility-tree` answers capability-missing with accessibility-tree as the reason",
        },
    }
}

/// The view-contract capability set this adapter declares.
///
/// It is a free function so that a test and the `Engine` implementation ask the same
/// table, and so the report can name it without a bootstrapped WebKit engine.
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
        | EngineCapability::Frames
        | EngineCapability::Proxy
        | EngineCapability::Storage => Support::Yes,
        EngineCapability::Permissions => Support::Negotiated {
            reason: "the adapter installs a permission-request handler that queues requests for \
                     apply_permission, but no real permission prompt is tested in this slice",
        },
        EngineCapability::Video => Support::Negotiated {
            reason: "WebKitGTK plays video through the system's GStreamer pipelines when the system has \
                     the codecs, and the host snapshots frames on its own clock",
        },
        EngineCapability::AccessibilityTree => Support::No {
            reason: "this adapter does not export the page's accessibility tree yet",
        },
        EngineCapability::Devtools => Support::No {
            reason: "this adapter hosts no inspector window and exposes no inspector endpoint",
        },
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
        request_blocking_header_rewrite_is_negotiated => RequestBlockingHeaderRewrite, "negotiated";
        downloads_is_implemented => Downloads, "yes";
        permissions_is_negotiated => Permissions, "negotiated";
        cookies_storage_proxy_is_implemented => CookiesStorageProxy, "yes";
        print_pdf_screenshot_is_negotiated => PrintPdfScreenshot, "negotiated";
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

    #[test]
    fn the_view_contract_answers_every_capability() {
        let capabilities = engine_capabilities();
        for capability in EngineCapability::ALL {
            let support = capabilities.support(capability);
            if support != Support::Yes {
                assert!(
                    support.reason().is_some_and(|reason| !reason.is_empty()),
                    "{capability} must say what is missing"
                );
            }
        }
        assert!(capabilities.supports(EngineCapability::Navigate));
        assert!(capabilities.supports(EngineCapability::Frames));
    }
}
