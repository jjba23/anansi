// anansi-engine-servo -- the experimental adapter's answers to the engine capability matrix.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What this experimental Servo adapter can do, row by row, and where the proof
//! lives (M12, ADR-082).
//!
//! [`section36`] is the audit `anansi --capabilities` prints, the same shape the
//! Chromium and WebKit adapters answer (README.md, the engine capability matrix).  It is
//! deliberately wider than [`EngineCapabilities`]: that type is the view seam's
//! narrow list, while the engine capability matrix also names the control plane's downloads,
//! permissions, print and devtools.
//!
//! This module is compiled without the `servo-runtime` feature on purpose: a
//! report must be able to say what the adapter declares even when `libservo` is
//! absent.  Servo is experimental and every gap here is a named `no` or a
//! negotiated condition with its reason -- never an untested claim.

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
            evidence: "the servo-probe attaches a view on a SoftwareRenderingContext and destroys it, and the adapter builds one libservo WebView per view",
        },
        Section36::NavigateReloadStopBackForward => Answer {
            row,
            support: Support::Negotiated {
                reason: "back and forward are the session's visit tree, not the engine's history list: the core moves the buffer's cursor and navigates every pane to that visit's URL, so the adapter has no back or forward call and needs none; and libservo 0.9's WebView exposes no stop-loading call, so stop refuses by name while navigate and reload work",
            },
            evidence: "the servo-probe navigates to a data: page and reloads it; stop is refused with the stop capability named because the experimental adapter has no stop call",
        },
        Section36::UrlTitleLoadEvents => Answer {
            row,
            support: Support::Yes,
            evidence: "the servo-probe reads the page's URL, title and a started/finished load from libservo's WebViewDelegate notifications",
        },
        Section36::EvaluatePreloadScripts => Answer {
            row,
            support: Support::No {
                reason: "evaluate is implemented and tested, but a document-start preload has no adapter path: the experimental Servo adapter installs no document-start script and refuses the rule by name",
            },
            evidence: "the servo-probe evaluates a script in a real page; set_preload_scripts refuses a non-empty rule set with the preload capability named",
        },
        Section36::InjectCss => Answer {
            row,
            support: Support::No {
                reason: "libservo 0.9 does not implement document.adoptedStyleSheets, which is how the host's content script inserts a mode's stylesheet (M6-05), so an injected sheet does not apply; a <style> element works through evaluate, and the host path is the one this row names",
            },
            evidence: "the servo-probe measured `'adoptedStyleSheets' in document` as false and a constructed CSSStyleSheet not applying; a style element only shows the engine's evaluate path, not the host's content rule",
        },
        Section36::FindWithMatchCount => Answer {
            row,
            support: Support::Negotiated {
                reason: "libservo 0.9's WebView has no native find call; the host's content-script find counts matches through the engine's evaluate capability (M2-04), so a search answers with a match count on a page that can evaluate script",
            },
            evidence: "libservo 0.9's WebView has no native find call, so find refuses with the capability named; the host's content-script find counts matches through the adapter's evaluate capability (M2-04), and the servo-probe evaluates a real page's script through that same path",
        },
        Section36::ZoomViewportScale => Answer {
            row,
            support: Support::Yes,
            evidence: "the servo-probe sets a page zoom through WebView::set_page_zoom and requires window.innerWidth to shrink; attach, resize and the software surface carry the rectangle and scale",
        },
        Section36::RequestBlockingHeaderRewrite => Answer {
            row,
            support: Support::No {
                reason: "this experimental Servo adapter applies no request interception rules: libservo's network layer is not wired to an embedder rule set",
            },
            evidence: "set_intercept_rules refuses a non-empty rule set with the reason naming the gap; the probe loads pages with no rules",
        },
        Section36::Downloads => Answer {
            row,
            support: Support::No {
                reason: "this experimental Servo adapter installs no download delegate, so a page's download is neither written nor reported",
            },
            evidence: "no download path exists in the adapter; a real page's download is not reported",
        },
        Section36::Permissions => Answer {
            row,
            support: Support::No {
                reason: "this experimental Servo adapter installs no permission delegate, so a page's permission request is denied by libservo's default and never reaches the core",
            },
            evidence: "apply_permission refuses with the permissions capability named; the core's records are unchanged",
        },
        Section36::CookiesStorageProxy => Answer {
            row,
            support: Support::No {
                reason: "this experimental Servo adapter configures no per-view cookie store, site-data clear or proxy: libservo's network manager keeps one in-memory store for the process",
            },
            evidence: "set_proxy and clear_storage refuse with the capability named; the adapter holds no per-view cookie store, site-data clear or proxy",
        },
        Section36::PrintPdfScreenshot => Answer {
            row,
            support: Support::Negotiated {
                reason: "a screenshot works through libservo's software surface (paint and read back as a bitmap) and save-page kind screenshot writes a BMP; there is no print-to-PDF path in the experimental adapter, so save-page kind pdf refuses by name",
            },
            evidence: "the servo-probe reads a painted frame's pixels off the software rendering context and saves a 24-bit BMP screenshot; printing to PDF is refused with the reason",
        },
        Section36::Devtools => Answer {
            row,
            support: Support::No {
                reason: "this experimental Servo adapter builds libservo without its devtools feature and opens no inspector",
            },
            evidence: "open_devtools refuses with the devtools capability named; the adapter holds no inspector",
        },
        Section36::AccessibilityTree => Answer {
            row,
            support: Support::No {
                reason: "this experimental Servo adapter does not export the page's accessibility tree yet",
            },
            evidence: "accessibility_tree refuses with the accessibility-tree capability named; libservo's accesskit tree is not read by the adapter",
        },
    }
}

/// The view-contract capability set this adapter declares.
///
/// It is a free function so that a test and the `Engine` implementation ask the
/// same table, and so the report can name it without an initialised Servo engine.
#[must_use]
pub fn engine_capabilities() -> EngineCapabilities {
    EngineCapabilities::declare(|capability| match capability {
        EngineCapability::Navigate
        | EngineCapability::Reload
        | EngineCapability::Zoom
        | EngineCapability::Evaluate
        | EngineCapability::ForwardedInput
        | EngineCapability::Frames => Support::Yes,
        EngineCapability::Stop => Support::No {
            reason: "libservo 0.9's WebView exposes no stop-loading call; a load in progress ends on its own",
        },
        EngineCapability::Preload => Support::No {
            reason: "this experimental Servo adapter installs no document-start scripts and refuses the rule by name",
        },
        EngineCapability::Find => Support::No {
            reason: "libservo 0.9's WebView has no native find; the host's content-script find counts matches through the engine's evaluate capability instead",
        },
        EngineCapability::Video => Support::No {
            reason: "this experimental Servo adapter builds libservo without its media stack",
        },
        EngineCapability::AccessibilityTree => Support::No {
            reason: "this experimental Servo adapter does not export the page's accessibility tree yet",
        },
        EngineCapability::Permissions => Support::No {
            reason: "this experimental Servo adapter installs no permission delegate, so a page's request never reaches the core",
        },
        EngineCapability::Devtools => Support::No {
            reason: "this experimental Servo adapter builds libservo without devtools",
        },
        EngineCapability::Proxy => Support::No {
            reason: "this experimental Servo adapter configures no per-view proxy",
        },
        EngineCapability::Storage => Support::No {
            reason: "this experimental Servo adapter keeps no per-view cookie store and clears no site data",
        },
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
        evaluate_preload_scripts_names_the_gap => EvaluatePreloadScripts, "no";
        inject_css_names_the_gap => InjectCss, "no";
        find_with_match_count_is_negotiated => FindWithMatchCount, "negotiated";
        zoom_viewport_scale_is_implemented => ZoomViewportScale, "yes";
        request_blocking_header_rewrite_names_the_gap => RequestBlockingHeaderRewrite, "no";
        downloads_is_named => Downloads, "no";
        permissions_is_named => Permissions, "no";
        cookies_storage_proxy_is_named => CookiesStorageProxy, "no";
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
    fn a_row_a_view_capability_claims_is_not_answered_missing() {
        let capabilities = engine_capabilities();
        for capability in EngineCapability::ALL {
            let Some(row) = row_for(capability) else {
                continue;
            };
            if matches!(capabilities.support(capability), Support::Yes) {
                assert!(
                    !matches!(answer(row).support, Support::No { .. }),
                    "{capability} is advertised but {row} is missing"
                );
            }
        }
    }
}
