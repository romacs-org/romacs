//! Which of the loads the session asked for a page's main frame is at.
//!
//! CEF names no request in its callbacks: it says a load started at a URL,
//! failed, or ended. Each request that may start one carries the session's
//! serial, and each end echoes the serial it ends, so a session waiting on
//! a load never takes an older one's end for it. [`Loads`] matches the two.
//! It is told what the session asks and what CEF says, and answers with
//! the [`End`] to push, if any; `state.rs` pushes it.
//!
//! Chromium has one navigation under way in a page, which a newer one
//! replaces, so one request waits for its document: the newest. The one it
//! replaces ends then and there, with no end of its own to push: the
//! session waits for the newest. That one's document may start all the
//! same, when Chromium had it at hand already; CEF says where the newest
//! goes within the call that asks for it ([`Loads::going`]), so a document
//! from elsewhere is not taken for it. One from the same URL is: the newest
//! then ends with it, and again with its own.
//!
//! A web page opens at a temporary `about:blank`, whose scripts are
//! registered before its URL loads ([`Start`]). Nothing CEF says of that
//! document is the page's.

use romacs_browser_proto::{Go, PageEvent};

/// CEF's error code of a load given up (`ERR_ABORTED`).
pub const ABORTED: i64 = -3;

/// Where a load Chromium refuses to start fails, not at the URL it was for.
const BLOCKED: &str = "about:blank#blocked";

/// Where a request goes.
#[derive(Debug, PartialEq, Eq)]
enum Target {
    /// Unknown: a reload, or a move in history CEF has not named yet.
    Unnamed,
    /// The session's words for it, which CEF has not named yet.
    Address(String),
    /// CEF's name for the history entry a move goes to.
    History(String),
    /// CEF's name for what it loads.
    Going(String),
}

impl Target {
    fn of(url: &str) -> Self {
        match url {
            "" => Self::Unnamed,
            // CEF asks nobody before it goes there.
            "about:blank" => Self::Going(url.to_owned()),
            _ => Self::Address(url.to_owned()),
        }
    }

    /// CEF's name for it.
    fn named(&self) -> Option<&str> {
        match self {
            Self::Unnamed | Self::Address(_) => None,
            Self::History(url) | Self::Going(url) => Some(url),
        }
    }

    /// Whether what CEF says of URL may be of this request.
    fn may_be(&self, url: &str) -> bool { self.named().is_none_or(|named| named == url) }
}

/// A request whose main frame has not started yet.
#[derive(Debug, PartialEq, Eq)]
struct Request {
    /// The session's serial.
    load: u32,
    target: Target,
    /// The session asked for a stop CEF has yet to make.
    stopping: bool,
}

/// Only the session's navigation has a serial to settle. A link or script
/// can already be leaving a document when CEF reports that document's end.
#[derive(Debug, PartialEq, Eq, Default)]
enum Waiting {
    #[default]
    None,
    Session(Request),
    Page(String),
}

impl Waiting {
    /// Consume the navigation if CEF names it, returning only a session serial.
    fn take_matching(&mut self, url: &str, matches: impl FnOnce(&Request) -> bool) -> Option<u32> {
        match self {
            Self::Page(target) if target == url || url == BLOCKED => {}
            Self::Session(request) if matches(request) => {}
            _ => return None,
        }
        self.take()
    }

    fn take(&mut self) -> Option<u32> {
        match std::mem::take(self) {
            Self::Session(request) => Some(request.load),
            Self::None | Self::Page(_) => None,
        }
    }
}

/// How the page's first document comes.
#[derive(Debug, PartialEq, Eq)]
enum Start {
    /// The blank document stands while PENDING script registrations are
    /// unanswered. A stop keeps URL for a later reload.
    Waiting { url: String, pending: u32, stopped: bool },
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
    /// Neither the session nor the page is waiting for another load.
    pub idle: bool,
}

/// The loads of one page.
#[derive(Debug, PartialEq, Eq)]
pub struct Loads {
    /// The newest navigation, until its document starts or it is canceled.
    waiting: Waiting,
    /// Main-frame navigations begun, including documents restored from history.
    pub navigations: u64,
    /// The last main-frame refusal, until a real document starts.
    pub error: Option<(String, i64)>,
    /// The serial of the session's latest request.
    latest: u32,
    /// The serial of the load the main frame started last, or of a request
    /// replaced since, and the URL of the document it started last.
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
    start: Start,
}

fn is_error_page(url: &str) -> bool { url.starts_with("chrome-error:") }

impl Loads {
    /// The loads of a page that loads URL as serial LOAD. No serial names a
    /// URL that is empty: whatever loads first is that load.
    #[must_use]
    pub fn new(url: &str, load: u32) -> Self {
        let waiting = Waiting::Session(Request { load, target: Target::of(url), stopping: false });
        Self { waiting, navigations: 0, error: None, latest: load, started: 0, started_url: None, error_page: None, error_page_aborted: false, start: Start::Own }
    }

    /// As [`Loads::new`], URL loading only after a blank document and its
    /// scripts ([`Loads::launch`]).
    #[must_use]
    pub fn behind_blank(url: &str, load: u32) -> Self {
        Self { start: Start::Waiting { url: url.to_owned(), pending: 0, stopped: false }, ..Self::new(url, load) }
    }

    /// The serial of the load the main frame started last, or of a request
    /// replaced since.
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
    pub fn waits(&self) -> bool { matches!(self.start, Start::Waiting { stopped: false, .. }) }

    /// A script registration the URL waits for was sent.
    pub fn script_sent(&mut self) {
        if let Start::Waiting { pending, .. } = &mut self.start { *pending += 1; }
    }

    /// One was answered, or never went: whether the URL waits for no other.
    pub fn script_done(&mut self) -> bool {
        let Start::Waiting { pending, .. } = &mut self.start else { return false };
        *pending = pending.saturating_sub(1);
        self.ready()
    }

    /// Whether the URL waits, for no registration.
    #[must_use]
    pub fn ready(&self) -> bool { matches!(self.start, Start::Waiting { pending: 0, stopped: false, .. }) }

    /// The URL that waited, to be loaded now.
    pub fn launch(&mut self) -> Option<String> {
        let Start::Waiting { url, pending, stopped } = &mut self.start else { return None };
        // The script timeout may have elapsed while stopped.
        *pending = 0;
        if *stopped { return None }
        let url = std::mem::take(url);
        // A blank document the session asked for is the page's own.
        self.start = if url == "about:blank" { Start::Own } else { Start::Blank };
        Some(url)
    }

    /// The page closes: a URL that waits is never loaded.
    pub fn close(&mut self) {
        if matches!(self.start, Start::Waiting { .. }) { self.start = Start::Blank; }
    }

    /// CEF is about to load URL in the main frame, by a server's REDIRECT or
    /// not. Even an intercepted link names a session request for its abort.
    /// Only an accepted browse can leave the page itself waiting.
    /// Return whether a new navigation began.
    pub fn going(&mut self, url: &str, redirect: bool, accepted: bool) -> bool {
        let began = accepted && !redirect && !self.is_blank(url) && !is_error_page(url);
        // Chromium retries a refused address and aborts without replacing
        // the error page. Only started() knows that a document replaced it.
        if began { self.navigations += 1; }
        if let Waiting::Session(request) = &mut self.waiting {
            if redirect || !matches!(request.target, Target::Going(_)) {
                request.target = Target::Going(url.to_owned());
            }
        } else if accepted && !self.is_blank(url) {
            self.waiting = Waiting::Page(url.to_owned());
        }
        began
    }

    /// The main frame started a load at URL: that of the request that
    /// waits, unless it goes elsewhere. An error page's own start is no
    /// request's. Return whether this is also the first word of the
    /// navigation: a cached document can start with no browse callback.
    pub fn started(&mut self, url: &str) -> bool {
        if self.is_blank(url) || is_error_page(url) { return false }
        let began = match &self.waiting {
            Waiting::Page(_) => false,
            Waiting::Session(request) => !matches!(&request.target, Target::Going(to) if to != "about:blank"),
            Waiting::None => true,
        };
        if began { self.navigations += 1; }
        self.error = None;
        self.start = Start::Own;
        if let Some(load) = self.waiting.take_matching(url, |request| request.target.may_be(url)) { self.started = load; }
        self.started_url = Some(url.to_owned());
        began
    }

    /// The load of URL failed with CODE before it committed: the request
    /// that waits, unless it goes elsewhere. A replaced request is aborted
    /// before CEF names the newer one, an error page's load after it shows:
    /// those end nothing.
    pub fn failed(&mut self, url: &str, code: i64) -> Option<End> {
        if self.is_blank(url) { return None }
        if is_error_page(url) {
            self.error_page_aborted = code == ABORTED;
            return None;
        }
        if code != ABORTED { self.error = Some((url.to_owned(), code)); }
        if self.start == Start::Blank { self.start = Start::Own; }
        let its_own = |request: &Request| if code == ABORTED {
            request.target.named() == Some(url)
        } else {
            url == BLOCKED || request.target.may_be(url)
        };
        let load = self.waiting.take_matching(url, its_own)?;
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
        if let Waiting::Session(request) = &mut self.waiting && request.load == load && request.target == Target::Unnamed {
            request.target = Target::History(url);
        }
    }

    /// CEF stopped loading, the page at URL. CEF makes one load of two
    /// reloads and none of a move back and forth, and says nothing of the
    /// one it drops, nor of a move within the document: a reload or a move
    /// that still waits ends here. (A navigation's failure or new address
    /// names it.) So does what the session stopped, as aborted unless the
    /// page got there.
    pub fn stopped(&mut self, url: &str) -> Option<End> {
        let Waiting::Session(Request { target, stopping, .. }) = &self.waiting else {
            self.waiting = Waiting::None;
            return None;
        };
        let there = !self.at_blank() && match target {
            Target::Unnamed => !stopping,
            Target::History(asked) => asked == url,
            Target::Address(_) | Target::Going(_) => false,
        };
        if there { return self.moved_within(url) }
        if *stopping { self.give_up() } else { None }
    }

    /// The page's address changed FROM one TO another. The document's own
    /// change of it (a script's `history.replaceState`) goes with it. A
    /// navigation straight to a fragment has no document start: it ends
    /// here.
    pub fn address(&mut self, from: &str, to: &str) -> Option<End> {
        if self.started_url.as_deref() == Some(from) { self.started_url = Some(to.to_owned()); }
        let within = to.contains('#') && to.split('#').next() == from.split('#').next();
        let asked = matches!(&self.waiting, Waiting::Session(Request { target: Target::Address(asked), .. }) if asked.contains('#'));
        if within && asked { self.moved_within(to) } else { None }
    }

    /// The request that waits brought the page to URL with no new document.
    fn moved_within(&mut self, url: &str) -> Option<End> {
        self.started = self.waiting.take()?;
        self.started_url = Some(url.to_owned());
        Some(self.end(PageEvent::LoadFinished, 0, self.started))
    }

    fn end(&self, event: PageEvent, status: i64, load: u32) -> End { End { event, status, load, idle: self.waiting == Waiting::None } }

    /// The session asked for URL as serial LOAD: whether it waits for the
    /// page's scripts, in place of the URL that did.
    pub fn navigate(&mut self, load: u32, url: &str) -> bool {
        let new = self.request(load, Target::of(url));
        if let Start::Waiting { url: waiting, stopped, .. } = &mut self.start {
            if !*stopped {
                url.clone_into(waiting);
                return true;
            }
            self.start = Start::Blank;
        }
        if new && url == "about:blank" { self.start = Start::Own; }
        false
    }

    /// The session asked to move the page as GO says, as serial LOAD: one
    /// that starts no load (a stop) keeps the latest's. Whether CEF is to
    /// carry it out, and the end it makes, if any: while the page's URL
    /// waits, CEF, still at the blank document, hears of no reload, which is
    /// of that URL, nor of a stop. A reload launches when [`Loads::ready`].
    pub fn go(&mut self, go: Go, load: u32) -> (bool, Option<End>) {
        match (&mut self.start, go) {
            (Start::Waiting { url, stopped, .. }, Go::Reload | Go::ReloadUncached) => {
                *stopped = false;
                let target = Target::of(url);
                self.request(load, target);
                (false, None)
            }
            (Start::Waiting { stopped, .. }, Go::Stop) => {
                *stopped = true;
                (false, self.give_up())
            }
            (_, Go::Stop) => {
                if let Waiting::Session(request) = &mut self.waiting { request.stopping = true; }
                (true, None)
            }
            _ => {
                self.request(load, Target::Unnamed);
                (true, None)
            }
        }
    }

    /// The page stays where it is: its leave-page question was refused, so
    /// the load the session asked for never starts, and CEF says nothing of
    /// it. It ends as aborted.
    pub fn give_up(&mut self) -> Option<End> {
        let load = self.waiting.take()?;
        Some(self.end(PageEvent::LoadFailed, ABORTED, load))
    }

    /// Note request LOAD to TARGET, in place of the one that waits, the
    /// last failure behind it: whether it is a new one.
    fn request(&mut self, load: u32, target: Target) -> bool {
        if self.latest == load { return false }
        self.latest = load;
        if let Some((_, load)) = &mut self.error_page { *load = None; }
        if let Some(replaced) = self.waiting.take() { self.started = replaced; }
        self.waiting = Waiting::Session(Request { load, target, stopping: false });
        true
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
    fn history_can_restore_a_document_without_a_browse() {
        let mut loads = at_a();
        let initial = loads.navigations;
        loads.go(Go::Back, 2);
        loads.destination(2, B.into());
        loads.started(B);
        assert_eq!(loads.navigations, initial + 1);
        loads.started(A); // history.back() in the page
        assert_eq!(loads.navigations, initial + 2);
    }

    #[test]
    fn redirects_and_starts_do_not_repeat_a_browse() {
        let mut loads = Loads::behind_blank(A, 1);
        loads.started("about:blank");
        loads.launch();
        loads.going(A, false, true);
        loads.going(B, true, true);
        loads.started(B);
        assert_eq!(loads.navigations, 1);
        loads.going("mailto:x@example.invalid", false, false);
        loads.going(A, false, true);
        loads.going(B, false, true);
        loads.started(B);
        assert_eq!(loads.navigations, 3);
    }

    #[test]
    fn a_refusal_survives_the_error_page_but_not_a_cached_back() {
        let mut loads = at_a();
        let initial = loads.navigations;
        loads.going(B, false, true);
        loads.failed(B, -102);
        loads.started("chrome-error://chromewebdata/");
        assert_eq!(loads.navigations, initial + 1);
        assert_eq!(loads.error, Some((B.into(), -102)));
        loads.started(A);
        assert_eq!(loads.navigations, initial + 2);
        assert_eq!(loads.error, None);
        loads.going(B, false, true);
        loads.failed(B, -102);
        loads.going(B, false, true);
        loads.failed(B, ABORTED);
        assert_eq!(loads.error, Some((B.into(), -102)), "an aborted retry still shows the refusal");
        loads.going(A, false, true);
        loads.started(A);
        assert_eq!(loads.error, None);
    }

    #[test]
    fn a_page_navigation_outlives_the_document_that_sent_it() {
        let mut loads = Loads::new(A, 1);
        loads.started(A);
        loads.going(B, false, true);
        loads.going("https://b.test/next", false, true);
        assert_eq!(loads.failed(B, ABORTED), None);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 1, false)));
        loads.started("https://b.test/next");
        assert_eq!(loads.finished("https://b.test/next", 200), Some(finished(200, 1, true)));
    }

    #[test]
    fn a_canceled_page_navigation_leaves_no_wait_or_session_end() {
        let pending = || {
            let mut loads = Loads::new(A, 1);
            loads.started(A);
            loads.going(B, false, true);
            loads
        };
        let mut loads = pending();
        assert_eq!(loads.give_up(), None, "refused leave");
        loads.going("mailto:reader@example.org", false, false);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 1, true)));

        let mut loads = pending();
        assert_eq!(loads.failed(B, ABORTED), None);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 1, true)));

        let mut loads = pending();
        assert_eq!(loads.stopped(A), None);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 1, true)));
    }

    #[test]
    fn a_load_ends_as_its_own_request_while_a_newer_one_waits() {
        let mut loads = Loads::new(A, 1);
        assert!(!loads.navigate(2, B));
        loads.going(B, false, true);
        // The first commits after the second was asked for.
        loads.started(A);
        assert_eq!(loads.finished(A, 200), Some(finished(200, 1, false)));
        loads.started(B);
        assert_eq!(loads.finished(A, 200), None, "an older document's end");
        assert_eq!(loads.finished(B, 404), Some(finished(404, 2, true)));
    }

    /// CEF names a request's URL in its own way, and a server may send it
    /// elsewhere; the page's own navigations are not the request's.
    #[test]
    fn a_request_is_known_by_the_url_cef_gives_it() {
        let landed = "https://b.test/landed";
        let mut loads = at_a();
        loads.navigate(2, "https://b.test");
        loads.going(B, false, true);
        loads.going("https://a.test/own", false, true);
        loads.started("https://a.test/own");
        assert_eq!(loads.failed("https://a.test/own", -105), None);
        loads.going(landed, true, true);
        loads.started(landed);
        assert_eq!(loads.finished(landed, 200), Some(finished(200, 2, true)));

        loads.navigate(3, "blob:nothing");
        loads.going("blob:nothing", false, true);
        assert_eq!(loads.failed(BLOCKED, -6), Some(failed(-6, 3, true)));
    }

    #[test]
    fn a_replaced_requests_abort_ends_nothing() {
        let mut loads = at_a();
        loads.navigate(2, B);
        loads.navigate(3, A);
        assert_eq!(loads.failed(B, ABORTED), None);
        loads.going(A, false, true);
        assert_eq!(loads.failed(B, -105), None);
        assert_eq!(loads.failed(A, -105), Some(failed(-105, 3, true)));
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
        assert_eq!(loads.finished(A, 200), Some(finished(200, 3, true)));
        assert_eq!(loads.stopped(A), None);

        loads.go(Go::Back, 4);
        loads.destination(4, B.into());
        loads.go(Go::Forward, 5);
        assert_eq!(loads.failed(B, ABORTED), None);
        assert_eq!(loads.stopped(A), Some(finished(0, 5, true)));
        assert_eq!(loads.stopped(A), None);
    }

    #[test]
    fn a_navigation_after_folded_requests_waits_for_its_own_document() {
        let mut loads = at_a();
        loads.go(Go::Reload, 2);
        loads.going(A, false, true);
        loads.go(Go::Reload, 3);
        loads.navigate(4, B);
        assert_eq!(loads.failed(A, ABORTED), None);
        loads.going(B, false, true);
        loads.started(B);
        assert_eq!(loads.finished(B, 200), Some(finished(200, 4, true)));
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
            assert_eq!(loads.stopped(A), Some(failed(ABORTED, 2, true)));

            // The next request may come before CEF's word.
            loads.go(go, 3);
            loads.go(Go::Stop, 3);
            loads.navigate(4, B);
            assert_eq!(loads.stopped(A), None);
            loads.started(B);
            assert_eq!(loads.stopped(B), None);
            assert_eq!(loads.finished(B, 200), Some(finished(200, 4, true)));
        }
    }

    #[test]
    fn a_load_that_commits_despite_a_stop_is_its_own() {
        let mut loads = at_a();
        loads.navigate(2, B);
        assert_eq!(loads.go(Go::Stop, 2), (true, None));
        loads.navigate(3, A);
        loads.going(A, false, true);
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
        // CEF has its own words for the fragment.
        loads.navigate(3, &format!("{A}#a b"));
        assert_eq!(loads.address(&part, &format!("{A}#a%20b")), Some(finished(0, 3, true)));
    }

    #[test]
    fn a_document_that_changes_its_address_as_it_loads_ends_all_the_same() {
        let (mut loads, own) = (at_a(), "https://b.test/own");
        loads.navigate(2, B);
        loads.started(B);
        assert_eq!((loads.address(A, B), loads.address(B, own)), (None, None));
        assert_eq!(loads.finished(own, 200), Some(finished(200, 2, true)));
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
    fn queued_url_reloads_after_stop_during_bootstrap() {
        let mut loads = Loads::behind_blank(A, 1);
        loads.script_sent();
        assert!(loads.navigate(2, B));
        assert_eq!(loads.go(Go::Stop, 2), (false, Some(failed(ABORTED, 2, true))));
        loads.script_done();
        assert_eq!(loads.launch(), None);
        assert_eq!(loads.go(Go::Reload, 3), (false, None));
        assert!(loads.ready());
        assert_eq!(loads.launch().as_deref(), Some(B));
        loads.started(B);
        assert_eq!(loads.finished(B, 200), Some(finished(200, 3, true)));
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
