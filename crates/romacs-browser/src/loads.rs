//! Which of the loads the session asked for a page's main frame is at.
//!
//! CEF names no request in its callbacks: it says a load started at a URL,
//! failed, or ended. Each request that may start one carries the session's
//! serial, and each end echoes the serial it ends, so a session waiting on
//! a load never takes an older one's end for it. [`Loads`] matches the two.
//! It is told what the session asks and what CEF says, and answers with
//! the [`End`] to push, if any; `state.rs` pushes it.
//!
//! A web page opens at a temporary `about:blank`, whose scripts are
//! registered before its URL loads ([`Start`]). Nothing CEF says of that
//! document is the page's.

use romacs_browser_proto::{Go, PageEvent};

/// CEF's error code of a load given up (`ERR_ABORTED`).
pub const ABORTED: i64 = -3;

/// Where a request goes.
#[derive(Debug, PartialEq, Eq)]
enum Target {
    /// Unknown: a reload, or a move in history CEF has not named yet.
    Unnamed,
    Address(String),
    History(String),
}

/// How the page's first document comes.
#[derive(Debug, PartialEq, Eq)]
enum Start {
    /// The blank document stands while PENDING script registrations are
    /// unanswered; then URL loads.
    Waiting { url: String, pending: u32 },
    /// The blank document stands until another starts.
    Blank,
    /// The page is at a document of its own, or was never at a blank one.
    Own,
}

/// A load that ended: what to push of it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct End {
    pub event: PageEvent,
    pub status: i64,
    /// The serial of the load it ends.
    pub load: u32,
    /// No newer load was asked for: the page is done loading.
    pub idle: bool,
}

/// The loads of one page.
#[derive(Debug, PartialEq, Eq)]
pub struct Loads {
    /// The loads asked for whose main frame has not started yet, oldest
    /// first, by serial.
    requested: Vec<(u32, Target)>,
    /// The serial of the session's latest request.
    latest: u32,
    /// The serial of the load the main frame started last, and its URL.
    started: u32,
    started_url: Option<String>,
    /// The error page CEF shows for the last failure, until its end (status
    /// 0): the URL that failed, and that load's serial until the next
    /// request. CEF may report the end after a newer request's load started
    /// at the same URL, where it ends nothing.
    error_page: Option<(String, Option<u32>)>,
    /// CEF aborted the error page as it loaded: the aborted end it reports
    /// next is that page's, though the frame may be at the next load's URL.
    error_page_aborted: bool,
    /// The latest load when the session asked for a stop CEF has yet to make.
    stopping: Option<u32>,
    start: Start,
}

fn is_error_page(url: &str) -> bool { url.starts_with("chrome-error:") }

impl Loads {
    /// The loads of a page that loads URL as serial LOAD. No serial names a
    /// URL that is empty: whatever loads first is that load.
    #[must_use]
    pub fn new(url: &str, load: u32) -> Self {
        let target = if url.is_empty() { Target::Unnamed } else { Target::Address(url.to_owned()) };
        Self { requested: vec![(load, target)], latest: load, started: 0, started_url: None, error_page: None, error_page_aborted: false, stopping: None, start: Start::Own }
    }

    /// As [`Loads::new`], URL loading only after a blank document and its
    /// scripts ([`Loads::launch`]).
    #[must_use]
    pub fn behind_blank(url: &str, load: u32) -> Self {
        Self { start: Start::Waiting { url: url.to_owned(), pending: 0 }, ..Self::new(url, load) }
    }

    /// The serial of the load the main frame started last.
    #[must_use]
    pub fn started_load(&self) -> u32 { self.started }

    /// Whether the temporary blank document stands.
    #[must_use]
    pub fn at_blank(&self) -> bool { self.start != Start::Own }

    /// Whether URL is the temporary blank document's.
    #[must_use]
    pub fn is_blank(&self, url: &str) -> bool { self.at_blank() && (url.is_empty() || url == "about:blank") }

    /// Whether the page's URL waits for its scripts.
    #[must_use]
    pub fn waits(&self) -> bool { matches!(self.start, Start::Waiting { .. }) }

    /// A script registration the URL waits for was sent.
    pub fn script_sent(&mut self) {
        if let Start::Waiting { pending, .. } = &mut self.start { *pending += 1; }
    }

    /// One was answered, or never went: whether the URL waits for no other.
    pub fn script_done(&mut self) -> bool {
        let Start::Waiting { pending, .. } = &mut self.start else { return false };
        *pending = pending.saturating_sub(1);
        *pending == 0
    }

    /// Whether the URL waits, for no registration.
    #[must_use]
    pub fn ready(&self) -> bool { matches!(self.start, Start::Waiting { pending: 0, .. }) }

    /// The URL that waited, to be loaded now.
    pub fn launch(&mut self) -> Option<String> {
        let Start::Waiting { url, .. } = &mut self.start else { return None };
        let url = std::mem::take(url);
        // A blank document the session asked for is the page's own.
        self.start = if url == "about:blank" { Start::Own } else { Start::Blank };
        Some(url)
    }

    /// The page closes: a URL that waits is never loaded.
    pub fn close(&mut self) {
        if self.waits() { self.start = Start::Blank; }
    }

    /// The main frame started a load at URL. CEF reports a start only once
    /// the load commits, so the load of an earlier request may start after a
    /// later one was asked for; loads start in request order, and one a
    /// newer request replaced fails (aborted) before it commits. So the
    /// start is the oldest waiting request's. An error page's own start is
    /// no request's.
    pub fn started(&mut self, url: &str) {
        if self.is_blank(url) || is_error_page(url) { return }
        self.start = Start::Own;
        if !self.requested.is_empty() { self.started = self.requested.remove(0).0; }
        self.started_url = Some(url.to_owned());
    }

    /// The load of URL failed with CODE before it committed: the waiting
    /// request for URL failed, else the oldest (CEF may report a URL it
    /// rewrote). A request a newer one replaced, aborted for it, ends
    /// nothing, and is never the newest; an abort with no request of its URL
    /// and none newer waiting (an error page's own load, which CEF aborts
    /// after it shows) takes no request, nor does an error page.
    pub fn failed(&mut self, url: &str, code: i64) -> Option<End> {
        if self.is_blank(url) { return None }
        if is_error_page(url) {
            self.error_page_aborted = code == ABORTED;
            return None;
        }
        if self.start == Start::Blank { self.start = Start::Own; }
        let aborted = code == ABORTED;
        let replaced = aborted && self.requested.len() > 1;
        let candidates = &self.requested[..self.requested.len() - usize::from(replaced)];
        let by_url = candidates.iter().position(|(_, asked)| matches!(asked, Target::Address(address) if address == url));
        let oldest = !candidates.is_empty() && (!aborted || replaced);
        let (load, _) = self.requested.remove(by_url.or(oldest.then_some(0))?);
        if replaced { return None }
        self.error_page = Some((url.to_owned(), Some(load)));
        Some(self.end(PageEvent::LoadFailed, code, load))
    }

    /// The load at URL finished with STATUS. The error page of the last
    /// failure (its own URL, or the failed one) ends as that load; once a
    /// newer request came, its end (status 0 at the failed URL, which CEF
    /// may report after the newer load's start) ends nothing. An end at
    /// another URL than the last start's is an older load's (an error page
    /// shown after a newer request): it settles nothing. Else the started
    /// load ended.
    pub fn finished(&mut self, url: &str, status: i64) -> Option<End> {
        if self.is_blank(url) { return None }
        let aborted = std::mem::take(&mut self.error_page_aborted) && status == ABORTED;
        let of_error = |(failed, load): &mut (String, Option<u32>)| {
            aborted || if load.is_some() { failed == url || is_error_page(url) } else { status == 0 && failed == url }
        };
        if let Some((_, load)) = self.error_page.take_if(of_error) {
            // Its failure said whether the page is done loading.
            return load.map(|load| End { event: PageEvent::LoadFinished, status, load, idle: false });
        }
        if aborted || is_error_page(url) || self.started_url.as_deref() != Some(url) { return None }
        self.error_page = None;
        Some(self.end(PageEvent::LoadFinished, status, self.started))
    }

    /// CEF named URL as where request LOAD, a move in history, goes: noted
    /// while it still waits for a start.
    pub fn destination(&mut self, load: u32, url: String) {
        if let Some((_, target @ Target::Unnamed)) = self.requested.iter_mut().find(|(serial, _)| *serial == load) {
            *target = Target::History(url);
        }
    }

    /// CEF stopped loading, the page at URL. CEF makes one load of two
    /// reloads and none of a move back and forth, and says nothing of the
    /// one it drops, nor of a move within the document: the newest request,
    /// if a reload or a move that still waits, ends here. (A navigation's
    /// failure or new address names it.) So does what the session stopped,
    /// as aborted unless the page got there.
    pub fn stopped(&mut self, url: &str) -> Option<End> {
        let stopping = self.stopping.take();
        let at = match stopping {
            Some(load) => self.requested.iter().position(|(serial, _)| *serial == load)?,
            None => self.requested.len().checked_sub(1)?,
        };
        let there = !self.at_blank() && match &self.requested[at].1 {
            Target::Unnamed => stopping.is_none(),
            Target::History(asked) => asked == url,
            Target::Address(_) => false,
        };
        if there { return Some(self.moved_within(url, at)) }
        stopping.map(|_| self.give_up_at(at))
    }

    /// The page's address changed FROM one TO another. A navigation straight
    /// to a fragment has no document start: it ends here.
    pub fn address(&mut self, from: &str, to: &str) -> Option<End> {
        let within = to.contains('#') && to.split('#').next() == from.split('#').next();
        let asked = matches!(self.requested.first(), Some((_, Target::Address(asked))) if asked == to);
        (within && asked).then(|| self.moved_within(to, 0))
    }

    /// The request AT brought the page to URL with no new document.
    fn moved_within(&mut self, url: &str, at: usize) -> End {
        self.started = self.take(at);
        self.started_url = Some(url.to_owned());
        self.end(PageEvent::LoadFinished, 0, self.started)
    }

    fn end(&self, event: PageEvent, status: i64, load: u32) -> End { End { event, status, load, idle: self.requested.is_empty() } }

    /// The session asked for URL as serial LOAD: whether it waits for the
    /// page's scripts, in place of the URL that did.
    pub fn navigate(&mut self, load: u32, url: &str) -> bool {
        let target = Target::Address(url.to_owned());
        if let Start::Waiting { url: waiting, .. } = &mut self.start {
            url.clone_into(waiting);
            self.replace(load, target);
            return true;
        }
        if self.request(load, target) && url == "about:blank" { self.start = Start::Own; }
        false
    }

    /// The session asked to move the page as GO says, as serial LOAD: one
    /// that starts no load (a stop) keeps the latest's. Whether CEF is to
    /// carry it out, and the end it makes, if any: while the page's URL
    /// waits, CEF, still at the blank document, hears of no reload, which is
    /// of that URL, nor of a stop, which gives it up.
    pub fn go(&mut self, go: Go, load: u32) -> (bool, Option<End>) {
        match (&self.start, go) {
            (Start::Waiting { url, .. }, Go::Reload) => {
                let target = Target::Address(url.clone());
                self.replace(load, target);
                (false, None)
            }
            (Start::Waiting { .. }, Go::Stop) => {
                self.start = Start::Blank;
                (false, self.give_up())
            }
            (_, Go::Stop) => {
                self.stopping = Some(self.latest);
                (true, None)
            }
            _ => {
                self.request(load, Target::Unnamed);
                (true, None)
            }
        }
    }

    /// The page stays where it is: its leave-page question was refused, so
    /// the loads the session asked for never start, and CEF says nothing of
    /// them. The newest ends as aborted, settling all of them.
    pub fn give_up(&mut self) -> Option<End> { self.requested.len().checked_sub(1).map(|at| self.give_up_at(at)) }

    /// End the request AT as aborted.
    fn give_up_at(&mut self, at: usize) -> End {
        let load = self.take(at);
        self.end(PageEvent::LoadFailed, ABORTED, load)
    }

    /// The serial of the request AT, which waits no longer, nor do those
    /// before it.
    fn take(&mut self, at: usize) -> u32 {
        let load = self.requested[at].0;
        self.requested.drain(..=at);
        load
    }

    /// Note request LOAD to TARGET, the last failure behind it: whether it
    /// is a new one.
    fn request(&mut self, load: u32, target: Target) -> bool {
        if self.latest == load { return false }
        self.latest = load;
        if let Some((_, load)) = &mut self.error_page { *load = None; }
        self.requested.push((load, target));
        true
    }

    /// Note request LOAD to TARGET in place of those that never got to CEF.
    fn replace(&mut self, load: u32, target: Target) {
        if self.latest != load { self.requested.clear(); }
        self.request(load, target);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "https://a.test/";
    const B: &str = "https://b.test/";

    fn finished(status: i64, load: u32, idle: bool) -> End { End { event: PageEvent::LoadFinished, status, load, idle } }
    fn failed(status: i64, load: u32, idle: bool) -> End { End { event: PageEvent::LoadFailed, status, load, idle } }

    /// A page whose load of A, serial 1, ended.
    fn at_a() -> Loads {
        let mut loads = Loads::new(A, 1);
        loads.started(A);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 1, true)));
        loads
    }

    #[test]
    fn a_load_ends_as_its_own_request_while_a_newer_one_waits() {
        let mut loads = Loads::new(A, 1);
        assert!(!loads.navigate(2, B));
        // The first commits after the second was asked for.
        loads.started(A);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 1, false)));
        loads.started(B);
        assert_eq!(loads.finished(A, 200), None, "an older document's end");
        assert_eq!(loads.finished(B, 404), Some(finished(404, 2, true)));
    }

    #[test]
    fn a_replaced_requests_abort_ends_nothing() {
        let mut loads = at_a();
        loads.navigate(2, B);
        loads.navigate(3, A);
        assert_eq!(loads.failed(B, ABORTED), None);
        assert_eq!(loads.failed("https://rewritten.test/", -105), Some(failed(-105, 3, true)), "the oldest, for a URL not asked for");
        assert_eq!(loads.failed(A, ABORTED), None, "the error page's own load");
    }

    #[test]
    fn an_error_page_ends_as_its_failed_load_or_not_at_all() {
        let mut loads = Loads::new(A, 1);
        assert_eq!(loads.failed(A, -102), Some(failed(-102, 1, true)));
        loads.started("chrome-error://chromewebdata/");
        assert_eq!(loads.finished("chrome-error://chromewebdata/", 0), Some(finished(0, 1, false)));

        loads.navigate(2, B);
        assert_eq!(loads.failed(A, ABORTED), None, "the error page's own load");
        loads.started(B);
        assert_eq!(loads.finished(B, 200), Some(finished(200, 2, true)));

        loads.navigate(3, A);
        assert_eq!(loads.failed(A, -102), Some(failed(-102, 3, true)));
        // The error page's end comes after the next load of its URL started.
        loads.navigate(4, A);
        loads.started(A);
        assert_eq!(loads.finished(A, 0), None);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 4, true)));
    }

    #[test]
    fn an_error_page_aborted_by_a_reload_does_not_end_it() {
        let mut loads = Loads::new(A, 1);
        assert_eq!(loads.failed(A, -6), Some(failed(-6, 1, true)));
        assert_eq!(loads.go(Go::Reload, 2), (true, None));
        loads.started(A);
        assert_eq!(loads.failed("chrome-error://chromewebdata/", ABORTED), None);
        assert_eq!(loads.finished(A, ABORTED), None, "the error page's end");
        assert_eq!(loads.finished(A, 200), Some(finished(200, 2, true)));
    }

    #[test]
    fn only_an_aborted_error_page_takes_an_aborted_end() {
        let at_error = |code, status| {
            let mut loads = Loads::new(A, 1);
            loads.failed(A, -6);
            loads.go(Go::Reload, 2);
            loads.started(A);
            assert_eq!(loads.failed("chrome-error://chromewebdata/", code), None);
            loads.finished(A, status)
        };
        assert_eq!(at_error(-6, 200), Some(finished(200, 2, true)));
        assert_eq!(at_error(ABORTED, 200), Some(finished(200, 2, true)));
        assert_eq!(at_error(ABORTED, ABORTED), None);
    }

    /// Of two reloads CEF makes one, and of a move back and forth none.
    #[test]
    fn what_still_waits_once_loading_stops_has_ended() {
        let mut loads = at_a();
        loads.go(Go::Reload, 2);
        loads.go(Go::Reload, 3);
        loads.started(A);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 2, false)));
        assert_eq!(loads.stopped(A), Some(finished(0, 3, true)));

        loads.go(Go::Back, 4);
        loads.destination(4, B.into());
        loads.go(Go::Forward, 5);
        assert_eq!(loads.failed(B, ABORTED), None);
        assert_eq!(loads.stopped(A), Some(finished(0, 5, true)));
        assert_eq!(loads.stopped(A), None);
    }

    #[test]
    fn a_reload_replaced_by_a_navigation_to_its_url_does_not_end_it() {
        let mut loads = at_a();
        loads.go(Go::Reload, 2);
        loads.navigate(3, A);
        assert_eq!(loads.failed(A, ABORTED), None);
        loads.started(A);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 3, true)));
    }

    #[test]
    fn a_move_in_history_ends_with_its_document_or_once_loading_stops() {
        let mut loads = at_a();
        assert_eq!(loads.go(Go::Back, 2), (true, None));
        loads.destination(2, B.into());
        assert_eq!(loads.stopped(A), None, "not there yet");
        loads.started(B);
        assert_eq!(loads.stopped(B), None, "its document's end is to come");
        assert_eq!(loads.finished(B, 200), Some(finished(200, 2, true)));

        loads.go(Go::Forward, 3);
        loads.destination(3, A.into());
        assert_eq!(loads.stopped(A), Some(finished(0, 3, true)));
        // A stop asks for no load, and at rest ends none.
        assert_eq!(loads.go(Go::Stop, 3), (true, None));
        assert_eq!(loads.stopped(A), None);
    }

    #[test]
    fn a_stop_ends_what_waits_once_loading_stops() {
        for go in [Go::Reload, Go::Back] {
            let mut loads = at_a();
            loads.go(go, 2);
            assert_eq!(loads.go(Go::Stop, 2), (true, None));
            // The next request may come before CEF's word.
            loads.navigate(3, B);
            assert_eq!(loads.stopped(A), Some(failed(ABORTED, 2, false)));
            loads.started(B);
            assert_eq!(loads.stopped(B), None);
            assert_eq!(loads.finished(B, 200), Some(finished(200, 3, true)));
        }
    }

    #[test]
    fn a_load_that_commits_despite_a_stop_is_its_own() {
        let mut loads = at_a();
        loads.navigate(2, B);
        assert_eq!(loads.go(Go::Stop, 2), (true, None));
        loads.navigate(3, A);
        loads.started(B);
        assert_eq!(loads.finished(B, 200), Some(finished(200, 2, false)));
        assert_eq!(loads.stopped(B), None);
        loads.started(A);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 3, true)));
    }

    #[test]
    fn a_navigation_to_a_fragment_ends_at_its_address() {
        let (mut loads, part) = (at_a(), format!("{A}#part"));
        assert_eq!(loads.address(A, &part), None, "a link of the page's");
        loads.navigate(2, &part);
        assert_eq!(loads.address(B, &part), None, "another document's");
        assert_eq!(loads.address(A, &part), Some(finished(0, 2, true)));
        assert_eq!(loads.finished(&part, 200), Some(finished(200, 2, true)));
    }

    #[test]
    fn a_refused_leave_ends_the_newest_request_for_all() {
        let mut loads = at_a();
        assert_eq!(loads.give_up(), None);
        loads.navigate(2, B);
        loads.navigate(3, B);
        assert_eq!(loads.give_up(), Some(failed(ABORTED, 3, true)));
        assert_eq!(loads.give_up(), None);
    }

    #[test]
    fn a_page_waits_at_a_blank_document_for_its_scripts() {
        let mut loads = Loads::behind_blank(A, 1);
        loads.script_sent();
        loads.script_sent();
        loads.started("about:blank");
        assert_eq!((loads.finished("about:blank", 200), loads.failed("", ABORTED)), (None, None));
        assert!(!loads.script_done());
        assert!(loads.navigate(2, B), "in place of the first");
        assert!(loads.script_done());
        assert_eq!(loads.launch().as_deref(), Some(B));
        assert_eq!((loads.launch(), loads.script_done()), (None, false), "once");
        assert!(loads.is_blank("about:blank"));
        loads.started(B);
        assert!(!loads.at_blank());
        assert_eq!(loads.finished(B, 200), Some(finished(200, 2, true)));
        assert_eq!(loads.launch(), None);
        assert!(!loads.is_blank("about:blank"), "now a page like another");
    }

    #[test]
    fn a_blank_page_asked_for_is_the_pages_own() {
        let mut loads = Loads::behind_blank(A, 1);
        assert!(loads.navigate(2, "about:blank"));
        assert_eq!(loads.launch().as_deref(), Some("about:blank"));
        loads.started("about:blank");
        assert_eq!(loads.finished("about:blank", 200), Some(finished(200, 2, true)));
    }

    #[test]
    fn while_its_url_waits_a_page_reloads_stops_and_closes_by_itself() {
        let mut loads = Loads::behind_blank(A, 1);
        assert_eq!(loads.go(Go::Reload, 2), (false, None));
        assert_eq!(loads.go(Go::Stop, 2), (false, Some(failed(ABORTED, 2, true))));
        assert_eq!(loads.launch(), None);
        assert!(!loads.navigate(3, B), "CEF's to load");
        loads.started(B);
        assert_eq!(loads.finished(B, 200), Some(finished(200, 3, true)));

        let mut closing = Loads::behind_blank(A, 1);
        closing.close();
        assert_eq!(closing.launch(), None);
    }
}
