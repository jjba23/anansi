// anansi-view -- the rows of the engine capability matrix in `docs/architecture.md`.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The engine capability matrix, as rows a report can name.
//!
//! The table in `docs/architecture.md` groups several engine calls into one row
//! (`navigate/reload/stop/back/forward`, for example).  A report that printed one
//! boolean per row would hide which part is missing, so each row here keeps the
//! table's wording and gets its own answer from the adapter.  The rows are data,
//! not a second engine contract: [`EngineCapability`](crate::EngineCapability) is
//! the narrow list the view seam needs, and this list is the wider audit that
//! includes the control plane's downloads, permissions, print and devtools.
//!
//! Every adapter that answers the table answers every row, with evidence for a
//! `yes` and a sentence for a `no`.  `--capabilities` prints those answers; a
//! test that asserts one row cannot pass by leaving the others out.

use std::fmt;

/// One row of the engine capability matrix.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Section36 {
    /// Attach a view to an engine and destroy it again.
    CreateDestroyView,
    /// Navigate, reload, stop, and move back or forward in history.
    NavigateReloadStopBackForward,
    /// Report a page's URL, title and load state as events.
    UrlTitleLoadEvents,
    /// Evaluate script, including a script that runs before the page loads.
    EvaluatePreloadScripts,
    /// Add a style sheet to the page.
    InjectCss,
    /// Search the page and report the match count and active match.
    FindWithMatchCount,
    /// Change page zoom, the viewport and the device scale.
    ZoomViewportScale,
    /// Block a request or rewrite its headers.
    RequestBlockingHeaderRewrite,
    /// Report a download's progress, end and cancellation.
    Downloads,
    /// Ask for and decide a page permission.
    Permissions,
    /// Read cookies, clear site data and route a view through a proxy.
    CookiesStorageProxy,
    /// Print, write a PDF or save a screenshot.
    PrintPdfScreenshot,
    /// Open a page inspector.
    Devtools,
    /// Export the page's accessibility tree.
    AccessibilityTree,
}

impl Section36 {
    /// Every row, in the table's order.
    pub const ALL: [Self; 14] = [
        Self::CreateDestroyView,
        Self::NavigateReloadStopBackForward,
        Self::UrlTitleLoadEvents,
        Self::EvaluatePreloadScripts,
        Self::InjectCss,
        Self::FindWithMatchCount,
        Self::ZoomViewportScale,
        Self::RequestBlockingHeaderRewrite,
        Self::Downloads,
        Self::Permissions,
        Self::CookiesStorageProxy,
        Self::PrintPdfScreenshot,
        Self::Devtools,
        Self::AccessibilityTree,
    ];

    /// The row's name in a report and a test: kebab-case, and stable.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::CreateDestroyView => "create-destroy-view",
            Self::NavigateReloadStopBackForward => "navigate-reload-stop-back-forward",
            Self::UrlTitleLoadEvents => "url-title-load-events",
            Self::EvaluatePreloadScripts => "evaluate-preload-scripts",
            Self::InjectCss => "inject-css",
            Self::FindWithMatchCount => "find-with-match-count",
            Self::ZoomViewportScale => "zoom-viewport-scale",
            Self::RequestBlockingHeaderRewrite => "request-blocking-header-rewrite",
            Self::Downloads => "downloads",
            Self::Permissions => "permissions",
            Self::CookiesStorageProxy => "cookies-storage-proxy",
            Self::PrintPdfScreenshot => "print-pdf-screenshot",
            Self::Devtools => "devtools",
            Self::AccessibilityTree => "accessibility-tree",
        }
    }

    /// The row's wording in the engine capability matrix of `docs/architecture.md`.
    ///
    /// The report prints this beside [`Section36::name`] so a person can find the
    /// row in the table without translating a kebab-case name back to prose.
    #[must_use]
    pub const fn table(self) -> &'static str {
        match self {
            Self::CreateDestroyView => "create/destroy view",
            Self::NavigateReloadStopBackForward => "navigate/reload/stop/back/forward",
            Self::UrlTitleLoadEvents => "URL/title/load events",
            Self::EvaluatePreloadScripts => "evaluate script, preload scripts",
            Self::InjectCss => "inject CSS",
            Self::FindWithMatchCount => "find with match count",
            Self::ZoomViewportScale => "zoom / viewport / device scale",
            Self::RequestBlockingHeaderRewrite => "request blocking / header rewrite",
            Self::Downloads => "downloads",
            Self::Permissions => "permissions",
            Self::CookiesStorageProxy => "cookies / clear storage / proxy",
            Self::PrintPdfScreenshot => "print / PDF / screenshot",
            Self::Devtools => "devtools",
            Self::AccessibilityTree => "accessibility tree",
        }
    }
}

impl fmt::Display for Section36 {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

#[cfg(test)]
mod tests {
    use super::Section36;

    #[test]
    fn every_row_has_a_unique_name_and_the_table_s_wording() {
        let mut names = Vec::new();
        let mut rows = Vec::new();
        for row in Section36::ALL {
            assert!(!row.name().is_empty(), "{row:?} has no name");
            assert!(!row.table().is_empty(), "{row:?} has no table wording");
            assert!(
                names.iter().all(|name| *name != row.name()),
                "{row:?} repeats a name"
            );
            assert!(
                rows.iter().all(|text| *text != row.table()),
                "{row:?} repeats a row"
            );
            names.push(row.name());
            rows.push(row.table());
        }
        assert_eq!(
            names.len(),
            14,
            "the engine capability matrix has fourteen rows"
        );
    }
}
