//! The downloads under way and whose page each is, by CEF's id. CEF asks
//! where a download goes and reports its changes in no promised order, and
//! says nothing of it once its page closed: the close says it canceled.

use std::collections::HashMap;

use romacs_browser_proto::{Download, DownloadAction, DownloadStatus};

/// One download under way, controlled by a C.
struct Under<C> {
    /// The page it came from.
    page: u64,
    /// What controls it, from its last change; none before the first.
    control: Option<C>,
    /// The session refused it, or asked to cancel it before a change
    /// brought a control.
    cancel: bool,
    /// Its last change, or what its prompt said of it before the first.
    last: Download,
}

/// The downloads under way.
pub struct Downloads<C>(HashMap<u32, Under<C>>);

impl<C> Default for Downloads<C> {
    fn default() -> Self { Self(HashMap::new()) }
}

impl<C: Clone> Downloads<C> {
    /// DOWNLOAD of PAGE is asked about: it is PAGE's from now on.
    pub fn asked(&mut self, page: u64, download: Download) {
        self.0.entry(download.id).or_insert(Under { page, control: None, cancel: false, last: download });
    }

    /// The control to do ACTION to download ID through; without one yet, a
    /// cancel waits for its first change.
    pub fn act(&mut self, id: u32, action: DownloadAction) -> Option<C> {
        let under = self.0.get_mut(&id)?;
        under.cancel |= action == DownloadAction::Cancel && under.control.is_none();
        under.control.clone()
    }

    /// DOWNLOAD of PAGE changed, CONTROL controlling it, kept while it
    /// runs. The control it replaces, for the caller to release, and
    /// whether to cancel the download now.
    pub fn updated(&mut self, page: u64, download: Download, control: Option<C>) -> (Option<C>, bool) {
        let id = download.id;
        if download.status.ended() {
            return (self.0.remove(&id).and_then(|under| under.control).or(control), false);
        }
        let under = self.0.entry(id).or_insert_with(|| Under { page, control: None, cancel: false, last: download.clone() });
        under.last = download;
        (std::mem::replace(&mut under.control, control), std::mem::take(&mut under.cancel))
    }

    /// PAGE closed: its downloads leave, each as canceled, with the control
    /// it held.
    pub fn close(&mut self, page: u64) -> Vec<(Download, Option<C>)> {
        self.0.extract_if(|_, under| under.page == page)
            .map(|(_, under)| (Download { status: DownloadStatus::Canceled, speed: 0, ..under.last }, under.control))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn download(received: i64, status: DownloadStatus) -> Download {
        Download { id: 7, url: "http://a/b".into(), path: String::new(), received, total: 9, speed: 3, status }
    }

    /// Whichever CEF tells first, a page's close says its download canceled
    /// once, as it last stood.
    #[test]
    fn a_close_cancels_a_download_once_in_either_order() {
        for (asked, changed, received) in [(true, false, 0), (false, true, 4), (true, true, 4)] {
            for prompt_first in [true, false] {
                let mut downloads = Downloads::<&str>::default();
                if asked && prompt_first { downloads.asked(1, download(0, DownloadStatus::Progress)); }
                if changed { assert_eq!(downloads.updated(1, download(4, DownloadStatus::Progress), Some("control")), (None, false)); }
                if asked && !prompt_first { downloads.asked(1, download(0, DownloadStatus::Progress)); }
                assert!(downloads.close(2).is_empty(), "another page's");
                let canceled = Download { speed: 0, ..download(received, DownloadStatus::Canceled) };
                assert_eq!(downloads.close(1), [(canceled, changed.then_some("control"))], "asked {asked}, changed {changed}, prompt first {prompt_first}");
                assert!(downloads.close(1).is_empty(), "said once");
            }
        }
    }

    #[test]
    fn a_close_says_nothing_of_a_download_that_ended() {
        for status in [DownloadStatus::Complete, DownloadStatus::Canceled, DownloadStatus::Interrupted] {
            let mut downloads = Downloads::default();
            downloads.asked(1, download(0, DownloadStatus::Progress));
            downloads.updated(1, download(4, DownloadStatus::Progress), Some("control"));
            assert_eq!(downloads.updated(1, download(9, status), None), (Some("control"), false));
            assert!(downloads.close(1).is_empty(), "{status:?}");
        }
    }

    /// A refusal before the first change waits for the control it brings.
    #[test]
    fn a_cancel_before_the_first_change_is_done_at_it() {
        let mut downloads = Downloads::default();
        downloads.asked(1, download(0, DownloadStatus::Progress));
        assert_eq!(downloads.act(7, DownloadAction::Cancel), None);
        assert_eq!(downloads.updated(1, download(0, DownloadStatus::Progress), Some("control")), (None, true));
        assert_eq!(downloads.act(7, DownloadAction::Pause), Some("control"));
    }
}
