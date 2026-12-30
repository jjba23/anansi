// anansi-engine-webkit -- the adapter's answers to the engine capability matrix.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What this WebKit adapter can do, row by row, and where the proof lives.
//!
//! [`section36`] is the audit `anansi --capabilities` prints, the same shape the
//! Chromium adapter answers (README.md, the engine capability matrix).  It is deliberately wider
//! than [`EngineCapabilities`]: that type is the view seam's narrow list, while
//! The engine capability matrix also names the control plane's downloads, permissions, print and
//! devtools.  A row that maps to a view capability reads its answer from
//! [`engine_capabilities`], so the two reports cannot drift.
//!
//! This module is compiled without the `webkit-runtime` feature on purpose: a report
//! must be able to say what the adapter declares even when WebKitGTK is absent.
//! `--engines` and this audit answer different questions -- whether this binary can
//! drive WebKit, and what the adapter would ask of it -- and both are useful when the
//! other is "no".

use anansi_view::{EngineCapabilities, EngineCapability, Section36, Support};

/// One the engine capability matrix 's answer, with the check that supports it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Answer {
    /// The row this answer is for.
    pub row: Section36,
    /// Yes, negotiated, or no with a reason.
    pub support: Support,
    /// The test, probe or absent path behind the answer.
    pub evidence: &'static str,
}

/// Every the engine capability matrix, in the table's order.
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
            // tree (the trees), so the adapter has no back/forward call and needs none.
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
            support: Support::Yes,
            evidence: "the conformance suite and the probe evaluate a script, and the probe registers a document-start preload through WebKitUserScript at Start, proving it ran before the page's inline script set the title",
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
                reason: "block and allow rules go through WebKitUserContentManager's WebKitUserContentFilter: the host, literal path, page domain, party and resource type are trigger fields, and allow rules compile after blocks as ignore-previous-rules; WebKitGTK 2.50.3 parses the content blocker's make-https and modify-headers actions and applies neither, and the format has no redirect action, so upgrade, redirect and headers are refused by name before anything is half-applied; a rule combining included and excluded page domains is refused because the format allows one top-document condition per trigger",
            },
            evidence: "the probe proves a blocked subresource never reaches its local listener and does reach it without the rule and again once the rules are cleared, that a path, page-domain, party, resource-type and allow rule each change what reaches a local listener, that an unchanged rule set reuses its saved filter and a changed one replaces it, and that upgrade, redirect, headers and mixed-domain rules are refused by name (ADRs 068, 069, 103)",
        },
        Section36::Downloads => Answer {
            row,
            support: Support::Yes,
            evidence: "the adapter connects NetworkSession's download-started and WebKitDownload's decide-destination, received-data, finished and failed signals and reports DownloadUpdate rows; the probe downloads a real Content-Disposition attachment and reads the bytes back",
        },
        Section36::Permissions => Answer {
            row,
            support: Support::Yes,
            evidence: "the probe loads a getUserMedia page on two origins: apply_permission denying the queued microphone request makes the page fail with NotAllowedError, and allowing it lets the request pass the permission step",
        },
        Section36::CookiesStorageProxy => Answer {
            row,
            support: Support::Yes,
            evidence: "each view has its own WebKitNetworkSession (ephemeral, or under ANANSI_CACHE_DIR) with Intelligent Tracking Prevention switched on; the probe sets a cookie in one view and reads it back from a second, which does not see it, sets and clears a per-view proxy, and clears one origin's data through WebKitWebsiteDataManager and requires the counts (ADR-069)",
        },
        Section36::PrintPdfScreenshot => Answer {
            row,
            support: Support::Yes,
            evidence: "the probe writes a 24-bit BMP screenshot and prints a real page to PDF headlessly: WebKitPrintOperation is driven to GTK's \"Print to File\" backend through GtkPrintSettings (printer, output URI, pdf format) and the probe requires the file to begin with %PDF-",
        },
        Section36::Devtools => Answer {
            row,
            support: Support::Yes,
            evidence: "developer extras are enabled and open_devtools shows WebKitWebInspector; the probe opens it and requires WebKit to create the inspector view",
        },
        Section36::AccessibilityTree => Answer {
            row,
            support: Support::Yes,
            evidence: "WebKitGTK publishes the page on the session's AT-SPI bus (its public API has no accessibility call at all), so the adapter reads it the way a screen reader does: org.a11y.atspi.Accessible objects from org.a11y.Bus's address, through our application root to the node the web content process serves for the view -- the view's own window off-screen or the labelled pane wrapper in the chrome window -- and the probe requires a real page's heading, link and button by role and name while the native split requires each view's export to carry its own heading (ADRs 067, 080)",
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
        EngineCapability::Permissions => Support::Yes,
        EngineCapability::Preload => Support::Yes,
        EngineCapability::Video => Support::Negotiated {
            reason: "WebKitGTK plays video through the system's GStreamer pipelines when the system has \
                     the codecs, and the host snapshots frames on its own clock",
        },
        EngineCapability::AccessibilityTree => Support::Yes,
        EngineCapability::Devtools => Support::Yes,
    })
}

/// The engine capability matrix row that a view-contract capability belongs to, when it has one.
///
/// A row can cover more than one capability, which is why the answer is a row and
/// not the other way around.  `None` is a capability the table's prose covers
/// without naming a row of its own.
#[must_use]
pub const fn row_for(capability: EngineCapability) -> Option<Section36> {
    match capability {
        EngineCapability::Find => Some(Section36::FindWithMatchCount),
        EngineCapability::Zoom => Some(Section36::ZoomViewportScale),
        EngineCapability::Preload => Some(Section36::EvaluatePreloadScripts),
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
        evaluate_preload_scripts_is_implemented => EvaluatePreloadScripts, "yes";
        inject_css_is_implemented => InjectCss, "yes";
        find_with_match_count_is_implemented => FindWithMatchCount, "yes";
        zoom_viewport_scale_is_implemented => ZoomViewportScale, "yes";
        request_blocking_header_rewrite_is_negotiated => RequestBlockingHeaderRewrite, "negotiated";
        downloads_is_implemented => Downloads, "yes";
        permissions_is_implemented => Permissions, "yes";
        cookies_storage_proxy_is_implemented => CookiesStorageProxy, "yes";
        print_pdf_screenshot_is_implemented => PrintPdfScreenshot, "yes";
        devtools_is_implemented => Devtools, "yes";
        accessibility_tree_is_implemented => AccessibilityTree, "yes";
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
