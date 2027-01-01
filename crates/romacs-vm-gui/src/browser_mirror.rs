//! What the session knows of its pages: their state as the helper last
//! pushed it, whether each one's load has ended, the events Lisp has not
//! taken yet, and the requests and watches waiting on them. The browser
//! service's reader thread applies the helper's pushes here and the VM's
//! thread reads; one lock holds it (`browser_service.rs`).
//!
//! A page's changes of state reach Lisp as one `state` event per drain,
//! the latest, however many pushes came; its edges (a load's end, a crash,
//! the helper's death, the close, a prompt or one gone, a page it opened)
//! each as one event, in order; a download's changes as one `download`
//! event per drain.
//!
//! A page a page opens (a popup, a link to a new tab) is the helper's:
//! it names it, above the session's own ids, and the mirror holds it as
//! one the session opened, under the opener's `popup` event. Each helper
//! counts its ids from a base of its own (`browser_service.rs`), so no id
//! names pages of two helpers. A page that closed itself says so in its
//! `closed` event (`:itself`).
//!
//! Some questions stall their page until Lisp answers, and Lisp answers
//! between commands, so the session never waits on itself: a question
//! but a download's fails the page's calls in flight, whose answers may
//! wait on it; while a script's dialog is up no call reaches the page
//! (its renderer waits on the dialog); while a dialog or HTTP credentials
//! are asked, a wait for the page's load ends. Prompts and downloads reach
//! Lisp under the session's ids (`browser_prompts::Asks`); the helper's
//! death ends its downloads as interrupted.

use std::collections::HashMap;
use std::os::fd::OwnedFd;

use romacs_browser_proto::{Ask, Download, PageEvent, PageState, PopupDisposition, Push};
use romacs_vm::{BrowserCallError, BrowserEvent, BrowserEventKind, BrowserField, BrowserPageState};

use crate::browser_prompts::{self, Asks, Fields, Stall};

/// A page's first load serial: its open's.
pub(crate) const FIRST_LOAD: u32 = 1;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Hosting {
    /// A non-self close before the first state means creation failed.
    OpeningPrivate,
    Hosted,
    /// Closing a page without a helper is the mirror's job.
    Orphan,
}

/// One page.
struct Page {
    state: BrowserPageState,
    /// Paired with the next State. A reader between records sees the old pair.
    navigation: (u64, Option<(String, i64)>),
    /// The serial of its latest load (its open, a navigation, a move in its
    /// history), and the highest serial whose end the helper reported: the
    /// latest load has settled once that reaches it.
    load: u32,
    ended: u32,
    hosting: Hosting,
    /// Its state changed since Lisp last took events.
    changed: bool,
}

impl Page {
    fn load_ended(&self) -> bool { self.ended >= self.load }

    fn snapshot(&self) -> BrowserPageState {
        BrowserPageState { load_ended: self.load_ended(), ..self.state.clone() }
    }
}

/// One request and its wake destination. A deferred caller has no
/// descriptor and looks again when the next event batch arrives.
struct Reply {
    /// None for a call on the helper itself.
    page: Option<u64>,
    ready: Option<OwnedFd>,
    answer: Option<Result<String, BrowserCallError>>,
}

impl Reply {
    /// Complete a still-pending slot. Deferred wakes coalesce until drain.
    fn complete(&mut self, answer: Result<String, BrowserCallError>, pending: &mut bool) {
        self.answer = Some(answer);
        if let Some(fd) = &self.ready { signal(fd); } else { *pending = true; }
    }
}

#[derive(Default)]
pub(crate) struct Mirror {
    pages: HashMap<u64, Page>,
    /// The pages whose state changed, in the order they first did.
    changed: Vec<u64>,
    edges: Vec<BrowserEvent>,
    replies: HashMap<u64, Reply>,
    replies_ready: bool,
    /// Watches: the page each is on, and its descriptor.
    watchers: HashMap<u64, (u64, OwnedFd)>,
    /// The prompts pages wait on Lisp to answer, and the downloads running.
    asks: Asks,
    /// Each changed download's session id, page and latest change, in the
    /// order they first changed since Lisp last took events.
    downloads: Vec<(u64, u64, Download)>,
    /// Why no helper serves the pages (it exited, or none could start):
    /// every page is dead, and every request fails with this.
    pub(crate) gone: Option<String>,
    /// Which helper the mirror follows: a reader thread of an earlier one
    /// changes nothing.
    pub(crate) generation: u64,
}

/// Make FD readable: its waiter's wait ends. An eventfd's counter only
/// saturates, so a write never blocks the reader for long.
pub(crate) fn signal(fd: &OwnedFd) { let _ = rustix::io::write(fd, &1_u64.to_ne_bytes()); }

fn page_state(state: &PageState) -> BrowserPageState {
    BrowserPageState { url: state.url.clone(), title: state.title.clone(), loading: state.loading, progress: state.progress,
                       can_go_back: state.can_go_back, can_go_forward: state.can_go_forward, editable_focus: state.editable_focus, ..BrowserPageState::default() }
}

fn menu_fields(menu: romacs_browser_proto::ContextMenu, document: u64) -> Fields {
    use BrowserField::{Flag, Int, Text, Texts};
    vec![
        (":serial", Int(i64::try_from(menu.serial).unwrap_or_default())),
        (":document", Int(i64::try_from(document).unwrap_or_default())),
        (":x", Int(menu.x.into())), (":y", Int(menu.y.into())),
        (":link", Text(menu.link)), (":raw-link", Text(menu.raw_link)),
        (":image", Text(menu.image)), (":selection", Text(menu.selection)),
        (":editable", Flag(menu.editable)), (":edit-flags", Int(menu.edit_flags.into())),
        (":misspelling", Text(menu.misspelling)), (":suggestions", Texts(menu.suggestions)),
        (":omitted", Texts(menu.omitted)),
    ]
}

impl Mirror {
    /// A page opened at URL, loading, its load serial [`FIRST_LOAD`].
    pub(crate) fn open(&mut self, page: u64, url: &str, awaiting_private: bool) {
        let hosting = if awaiting_private { Hosting::OpeningPrivate } else { Hosting::Hosted };
        let state = BrowserPageState { url: url.to_owned(), loading: true, ..BrowserPageState::default() };
        self.pages.insert(page, Page { state, navigation: (0, None), load: FIRST_LOAD, ended: 0, hosting, changed: false });
    }

    /// The serial for PAGE's next request: a new one when it starts a load
    /// (LOADS), else its latest load's, which the request leaves as it is.
    pub(crate) fn load_serial(&mut self, page: u64, loads: bool) -> Result<u32, String> {
        let page = self.pages.get_mut(&page).ok_or_else(|| format!("No browser page {page}"))?;
        if loads { page.load = page.load.wrapping_add(1); }
        Ok(page.load)
    }

    pub(crate) fn state(&self, page: u64) -> Result<BrowserPageState, String> {
        self.pages.get(&page).map(Page::snapshot).ok_or_else(|| format!("No browser page {page}"))
    }

    /// Whether PAGE's last load has ended, or the page waits on a prompt
    /// and so goes no further until Lisp answers.
    pub(crate) fn settled(&self, page: u64) -> Result<bool, String> {
        let asking = self.asks.stall(page) >= Stall::Load;
        self.pages.get(&page).map(|p| p.state.dead || p.load_ended() || asking).ok_or_else(|| format!("No browser page {page}"))
    }

    /// Whether events wait for Lisp.
    pub(crate) fn pending(&self) -> bool { self.replies_ready || !self.changed.is_empty() || !self.edges.is_empty() || !self.downloads.is_empty() }

    /// Apply PUSH. Ready is the service's, not the mirror's.
    pub(crate) fn apply(&mut self, push: Push) {
        match push {
            Push::Ready { .. } => {}
            Push::Navigation { page, count, error } => {
                if let Some(page) = self.pages.get_mut(&page) { page.navigation = (count, error); }
            }
            Push::State { page, state } => self.set_state(page, &state),
            Push::Event { page, event, status, load } => self.edge(page, event, status, load),
            Push::Reply { request, ok, result } => self.answer(request, if ok { Ok(result) } else { Err(BrowserCallError::Failed(result)) }),
            Push::Closed { page, itself } => self.closed(page, itself),
            Push::Prompt { page, prompt, ask } => self.ask(page, prompt, &ask),
            Push::PromptGone { page, prompt } => {
                if let Some(id) = self.asks.gone(prompt) {
                    self.push_fields(page, BrowserEventKind::PromptGone, browser_prompts::gone_fields(id));
                }
            }
            Push::Download { page, download } => self.download(page, download),
            Push::PopupOpened { opener, page, url, disposition } => self.popup(opener, page, &url, disposition, false),
            Push::PrivatePopupOpened { opener, page, url, disposition } => self.popup(opener, page, &url, disposition, true),
            Push::Mailto { page, url } => self.push_fields(page, BrowserEventKind::Mailto, vec![(":url", BrowserField::Text(url))]),
            Push::ContextMenu { page, menu } => {
                if let Some(entry) = self.pages.get(&page) {
                    let document = entry.state.document;
                    self.push_fields(page, BrowserEventKind::ContextMenu, menu_fields(menu, document));
                }
            }
            Push::Document { page, document } => self.set_document(page, document),
        }
    }

    /// OPENER opened PAGE at URL, to be shown as DISPOSITION says: PAGE is
    /// held as an open's, and Lisp hears it as OPENER's `popup`.
    fn popup(&mut self, opener: u64, page: u64, url: &str, disposition: PopupDisposition, private: bool) {
        // The helper has already created a popup, including a private one.
        self.open(page, url, false);
        let disposition = match disposition {
            PopupDisposition::Popup => "popup",
            PopupDisposition::ForegroundTab => "foreground-tab",
            PopupDisposition::BackgroundTab => "background-tab",
            PopupDisposition::NewWindow => "new-window",
        };
        let mut fields = vec![(":popup-page", BrowserField::Int(i64::try_from(page).unwrap_or(i64::MAX))), (":url", BrowserField::Text(url.to_owned())),
                          (":disposition", BrowserField::Symbol(disposition))];
        if private { fields.push((":private", BrowserField::Flag(true))); }
        self.push_fields(opener, BrowserEventKind::Popup, fields);
    }

    /// PAGE asks ASK as the helper's PROMPT: Lisp hears it, and what waits
    /// on the page stops waiting.
    fn ask(&mut self, page: u64, prompt: u64, ask: &Ask) {
        if !self.pages.contains_key(&page) { return }
        let (stall, fields) = self.asks.ask(page, prompt, ask);
        let stalls = stall >= Stall::Calls;
        for reply in self.replies.values_mut().filter(|reply| stalls && reply.page == Some(page) && reply.answer.is_none()) {
            reply.complete(Err(BrowserCallError::Asking(page)), &mut self.replies_ready);
        }
        self.push_fields(page, BrowserEventKind::Prompt, fields);
    }

    /// Lisp answered prompt ID: the helper's id for it, while it waits.
    pub(crate) fn answered(&mut self, id: u64) -> Result<u64, String> { self.asks.answered(id) }

    /// The helper's id for the session's download ID, while it runs.
    pub(crate) fn their_download(&self, id: u64) -> Result<u32, String> { self.asks.their_download(id) }

    /// DOWNLOAD of PAGE changed: the drain reports its latest change.
    fn download(&mut self, page: u64, download: Download) {
        let id = self.asks.download(page, &download);
        self.changed_download(id, page, download);
    }

    fn changed_download(&mut self, id: u64, page: u64, download: Download) {
        match self.downloads.iter_mut().find(|(known, _, _)| *known == id) {
            Some(known) => *known = (id, page, download),
            None => self.downloads.push((id, page, download)),
        }
    }

    fn push_fields(&mut self, page: u64, kind: BrowserEventKind, fields: Fields) {
        self.edges.push(BrowserEvent { page, kind, fields, ..BrowserEvent::default() });
        self.wake_watchers(page);
    }

    fn closed(&mut self, page: u64, itself: bool) {
        if !itself && self.pages.get(&page).is_some_and(|p| p.hosting == Hosting::OpeningPrivate) {
            let why = "The browser helper could not create a private page.";
            self.end_page(page, BrowserEventKind::StartFailed, why);
            self.fail_calls(why, |target| target == Some(page));
        } else {
            self.leave(page, itself);
        }
    }

    /// PAGE is gone, by ITSELF (`window.close()`) or not: it leaves, and
    /// Lisp hears `closed`, with `:itself` when it closed itself.
    fn leave(&mut self, page: u64, itself: bool) {
        if self.pages.remove(&page).is_none() { return }
        self.changed.retain(|&p| p != page);
        let fields = if itself { vec![(":itself", BrowserField::Flag(true))] } else { Vec::new() };
        self.push_fields(page, BrowserEventKind::Closed, fields);
    }

    /// Close an orphan locally. Otherwise the next close is expected,
    /// even if the helper has not sent the first state yet.
    pub(crate) fn request_close(&mut self, id: u64) -> Result<bool, String> {
        let page = self.pages.get_mut(&id).ok_or_else(|| format!("No browser page {id}"))?;
        if page.hosting == Hosting::Orphan {
            self.leave(id, false);
            return Ok(true);
        }
        page.hosting = Hosting::Hosted;
        Ok(false)
    }

    /// How many pages, requests and watches the mirror holds.
    pub(crate) fn sizes(&self) -> (usize, usize, usize) { (self.pages.len(), self.replies.len(), self.watchers.len()) }

    fn set_document(&mut self, id: u64, document: u64) {
        let Some(page) = self.pages.get_mut(&id) else { return };
        if page.hosting == Hosting::Orphan { return }
        page.hosting = Hosting::Hosted;
        page.state.document = document;
        self.mark_changed(id);
        self.wake_watchers(id);
    }

    fn set_state(&mut self, id: u64, state: &PageState) {
        let Some(page) = self.pages.get_mut(&id) else { return };
        if page.hosting == Hosting::Orphan { return }
        page.hosting = Hosting::Hosted;
        // A dead page stays dead whatever the helper says after; document survives state updates.
        let (navigations, error) = std::mem::take(&mut page.navigation);
        page.state = BrowserPageState { dead: page.state.dead, document: page.state.document, navigations, error, ..page_state(state) };
        self.mark_changed(id);
        self.wake_watchers(id);
    }

    /// PAGE's state changed since Lisp last took events.
    fn mark_changed(&mut self, id: u64) {
        if let Some(page) = self.pages.get_mut(&id) && !std::mem::replace(&mut page.changed, true) { self.changed.push(id); }
    }

    /// An edge of page ID: a load's end settles the loads up to its LOAD
    /// serial; Lisp sees every one, older loads' too.
    fn edge(&mut self, id: u64, event: PageEvent, status: i64, load: u32) {
        let Some(page) = self.pages.get_mut(&id) else { return };
        let ends = |page: &mut Page| page.ended = page.ended.max(load);
        let kind = match event {
            PageEvent::LoadFinished => { ends(page); BrowserEventKind::LoadFinished }
            PageEvent::LoadFailed => { ends(page); BrowserEventKind::LoadFailed }
            PageEvent::Crashed => {
                (page.state.dead, page.state.loading) = (true, false);
                BrowserEventKind::Crashed
            }
        };
        if kind == BrowserEventKind::Crashed { self.mark_changed(id); }
        self.push_edge(id, kind, status);
    }

    fn push_edge(&mut self, page: u64, kind: BrowserEventKind, status: i64) {
        self.edges.push(BrowserEvent { page, kind, status, ..BrowserEvent::default() });
        self.wake_watchers(page);
    }

    fn wake_watchers(&self, page: u64) {
        self.watchers.values().filter(|(on, _)| *on == page).for_each(|(_, fd)| signal(fd));
    }

    fn answer(&mut self, request: u64, answer: Result<String, BrowserCallError>) {
        // A request given up has no slot: its late answer is dropped.
        if let Some(reply) = self.replies.get_mut(&request) && reply.answer.is_none() {
            reply.complete(answer, &mut self.replies_ready);
        }
    }

    /// The helper ended: every page dead and settled, each with a `dead`
    /// event, and every waiter woken, its request failed.
    pub(crate) fn die(&mut self) { self.end(BrowserEventKind::Dead, "browser helper exited"); }

    /// No helper could start, for MESSAGE: every page waiting for it ends
    /// with a `start-failed` event saying so.
    pub(crate) fn fail_start(&mut self, message: &str) { self.end(BrowserEventKind::StartFailed, message); }

    /// No helper serves the pages: each live one dies with a KIND event, and
    /// each request fails, for WHY.
    fn end(&mut self, kind: BrowserEventKind, why: &str) {
        self.gone = Some(why.to_owned());
        let browser_prompts::Ended { prompts, downloads } = self.asks.end();
        for (page, prompt) in prompts {
            self.edges.push(BrowserEvent { page, kind: BrowserEventKind::PromptGone, fields: browser_prompts::gone_fields(prompt), ..BrowserEvent::default() });
        }
        for (page, id, download) in downloads {
            self.changed_download(id, page, download);
        }
        let mut ids: Vec<u64> = self.pages.keys().copied().collect();
        ids.sort_unstable();
        for id in ids { self.end_page(id, kind, why); }
        self.fail_calls(why, |_| true);
    }

    pub(crate) fn refuse_opens(&mut self, refused: &std::collections::BTreeMap<u64, bool>, why: &str) {
        for (&id, &closed) in refused {
            if closed { self.leave(id, false); } else { self.end_page(id, BrowserEventKind::StartFailed, why); }
        }
        self.fail_calls(why, |page| page.is_some_and(|id| refused.contains_key(&id)));
    }

    fn end_page(&mut self, id: u64, kind: BrowserEventKind, why: &str) {
        let Some(page) = self.pages.get_mut(&id) else { return };
        page.hosting = Hosting::Orphan;
        if page.state.dead { return }
        (page.state.dead, page.state.loading) = (true, false);
        self.mark_changed(id);
        let message = (kind == BrowserEventKind::StartFailed).then(|| why.to_owned());
        self.edges.push(BrowserEvent { page: id, kind, message, ..BrowserEvent::default() });
        self.wake_watchers(id);
    }

    fn fail_calls(&mut self, why: &str, affected: impl Fn(Option<u64>) -> bool) {
        for reply in self.replies.values_mut().filter(|reply| reply.answer.is_none() && affected(reply.page)) {
            reply.complete(Err(BrowserCallError::Failed(why.to_owned())), &mut self.replies_ready);
        }
    }

    pub(crate) fn hosted(&self, id: u64) -> bool {
        self.pages.get(&id).is_some_and(|page| page.hosting != Hosting::Orphan)
    }

    /// Await request ID's answer, a call on PAGE or the helper, on READY: whether to send
    /// the call. One on a page that waits on a prompt whose answer may block
    /// it is answered here; none is awaited when no helper serves the page.
    pub(crate) fn expect_reply(&mut self, id: u64, page: Option<u64>, ready: impl Into<Option<OwnedFd>>) -> Result<bool, String> {
        if let Some(why) = &self.gone { return Err(why.clone()) }
        let asking = page.filter(|&id| self.asks.stall(id) >= Stall::Calls);
        // The submitting poll checks for an immediate refusal itself.
        let ready = ready.into();
        if asking.is_some() && let Some(fd) = &ready { signal(fd); }
        self.replies.insert(id, Reply { page, ready, answer: asking.map(|id| Err(BrowserCallError::NotSent(id))) });
        Ok(asking.is_none())
    }

    /// Request ID's answer, once in; taken, the request is retired.
    pub(crate) fn take_reply(&mut self, id: u64) -> Option<Result<String, BrowserCallError>> {
        self.replies.get(&id)?.answer.as_ref()?;
        self.replies.remove(&id).and_then(|reply| reply.answer)
    }

    /// Give up request ID.
    pub(crate) fn cancel(&mut self, id: u64) { self.replies.remove(&id); }

    pub(crate) fn watch(&mut self, id: u64, page: u64, ready: OwnedFd) { self.watchers.insert(id, (page, ready)); }

    pub(crate) fn unwatch(&mut self, id: u64) { self.watchers.remove(&id); }

    /// A page handler may still own the last batch. Leave newer events
    /// coalescing in the mirror while it waits.
    pub(crate) fn take_wake(&mut self) -> Option<BrowserEvent> {
        std::mem::take(&mut self.replies_ready).then(|| BrowserEvent {
            kind: BrowserEventKind::ReplyReady, ..BrowserEvent::default()
        })
    }

    /// The events since the last drain: one `state` per changed page, the
    /// edges in order, then one `download` per changed download.
    pub(crate) fn take_events(&mut self) -> Vec<BrowserEvent> {
        let wake = self.take_wake();
        let changed = std::mem::take(&mut self.changed);
        let states = changed.into_iter().filter_map(|id| {
            let page = self.pages.get_mut(&id)?;
            page.changed = false;
            Some(BrowserEvent { page: id, state: Some(page.snapshot()), ..BrowserEvent::default() })
        });
        let downloads = std::mem::take(&mut self.downloads).into_iter()
            .map(|(id, page, download)| BrowserEvent { page, kind: BrowserEventKind::Download, fields: browser_prompts::download_fields(id, &download), ..BrowserEvent::default() });
        wake.into_iter().chain(states).chain(std::mem::take(&mut self.edges)).chain(downloads).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state(title: &str, loading: bool) -> Push {
        Push::State { page: 1, state: PageState { url: "file:///a".into(), title: title.into(), loading, ..PageState::default() } }
    }

    fn eventfd() -> OwnedFd { romacs_vm::host::eventfd().unwrap() }

    fn readable(fd: &OwnedFd) -> bool {
        let mut buf = [0_u8; 8];
        rustix::io::read(fd, &mut buf).is_ok()
    }

    #[test]
    fn a_refusal_is_published_with_its_state() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        let refused = Some(("http://127.0.0.1/b".into(), -102));
        mirror.apply(Push::Navigation { page: 1, count: 2, error: refused.clone() });
        let old = mirror.state(1).unwrap();
        assert_eq!((old.navigations, old.error), (0, None));
        assert!(!mirror.pending());
        mirror.apply(state("Failed", false));
        let current = mirror.state(1).unwrap();
        assert_eq!((current.navigations, current.error), (2, refused));
        assert_eq!(current.url, "file:///a");
    }

    #[test]
    fn a_pages_changes_are_one_state_event_per_drain() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        assert!(!mirror.pending());
        for title in ["", "A", "B", "C"] { mirror.apply(state(title, true)); }
        mirror.apply(Push::Event { page: 1, event: PageEvent::LoadFinished, status: 200, load: 1 });
        mirror.apply(state("C", false));
        assert!(mirror.pending());
        let events = mirror.take_events();
        let kinds: Vec<_> = events.iter().map(|e| e.kind).collect();
        assert_eq!(kinds, [BrowserEventKind::State, BrowserEventKind::LoadFinished]);
        assert_eq!(events[0].state.as_ref().map(|s| (s.title.as_str(), s.loading)), Some(("C", false)), "the latest state wins");
        assert_eq!(events[1].status, 200);
        assert!(!mirror.pending() && mirror.take_events().is_empty());
        mirror.apply(state("D", false));
        assert_eq!(mirror.take_events().len(), 1, "a drained page reports its next change");
    }

    #[test]
    fn a_crashed_page_says_so_and_stays_dead() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.apply(Push::Event { page: 1, event: PageEvent::Crashed, status: 9, load: 1 });
        mirror.apply(state("A", false));
        let events = mirror.take_events();
        assert_eq!(events.iter().map(|e| e.kind).collect::<Vec<_>>(), [BrowserEventKind::State, BrowserEventKind::Crashed]);
        assert!(events[0].state.as_ref().is_some_and(|s| s.dead), "the state event carries :dead");
        assert!(mirror.state(1).is_ok_and(|s| s.dead) && mirror.settled(1) == Ok(true));
    }

    #[test]
    fn a_load_settles_on_its_event_not_on_loading_false() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.apply(state("A", false));
        assert_eq!(mirror.settled(1), Ok(false));
        mirror.apply(Push::Event { page: 1, event: PageEvent::LoadFailed, status: -3, load: 1 });
        assert_eq!(mirror.settled(1), Ok(true));
        assert_eq!(mirror.load_serial(1, true), Ok(2));
        assert_eq!(mirror.settled(1), Ok(false));
        assert_eq!(mirror.load_serial(1, false), Ok(2), "a request that loads nothing keeps the serial");
    }

    #[test]
    fn an_older_loads_end_is_an_event_but_settles_nothing() {
        let mut mirror = Mirror::default();
        mirror.open(1, "about:blank", false);
        assert_eq!(mirror.load_serial(1, true), Ok(2));
        mirror.apply(Push::Event { page: 1, event: PageEvent::LoadFinished, status: 0, load: 1 });
        assert_eq!(mirror.settled(1), Ok(false), "the blank page's end is not the navigation's");
        mirror.apply(Push::Event { page: 1, event: PageEvent::LoadFinished, status: 200, load: 2 });
        assert_eq!(mirror.settled(1), Ok(true));
        let kinds: Vec<_> = mirror.take_events().iter().map(|e| (e.kind, e.status)).collect();
        assert_eq!(kinds, [(BrowserEventKind::LoadFinished, 0), (BrowserEventKind::LoadFinished, 200)], "Lisp sees both");
    }

    #[test]
    fn deferred_replies_wake_once_even_without_a_page_event() {
        let mut mirror = Mirror::default();
        for id in 1..=2 {
            mirror.expect_reply(id, Some(1), None).unwrap();
            mirror.apply(Push::Reply { request: id, ok: true, result: "null".into() });
        }
        assert!(mirror.pending());
        mirror.cancel(1);
        let batch = mirror.take_events();
        assert_eq!(batch.len(), 1);
        assert_eq!(batch[0].kind, BrowserEventKind::ReplyReady);
        assert!(!mirror.pending());
        assert_eq!(mirror.take_reply(1), None);
        assert_eq!(mirror.take_reply(2), Some(Ok("null".into())));
        assert_eq!(mirror.take_reply(2), None);
        mirror.apply(Push::Reply { request: 1, ok: true, result: "{}".into() });
        assert!(!mirror.pending());
    }

    #[test]
    fn replies_wake_their_waiter_and_late_ones_are_dropped() {
        let mut mirror = Mirror::default();
        let (kept, given_up) = (eventfd(), eventfd());
        mirror.expect_reply(7, Some(1), kept.try_clone().unwrap()).unwrap();
        mirror.expect_reply(8, Some(1), given_up.try_clone().unwrap()).unwrap();
        mirror.cancel(8);
        assert_eq!(mirror.take_reply(7), None);
        mirror.apply(Push::Reply { request: 8, ok: true, result: "{}".into() });
        mirror.apply(Push::Reply { request: 7, ok: true, result: "{\"x\":2}".into() });
        assert!(readable(&kept) && !readable(&given_up));
        assert_eq!(mirror.take_reply(7), Some(Ok("{\"x\":2}".into())));
        assert_eq!(mirror.take_reply(7), None, "taken once");
    }

    #[test]
    fn the_helpers_death_kills_every_page_and_fails_every_request() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.open(2, "file:///b", false);
        let (reply, watch) = (eventfd(), eventfd());
        mirror.expect_reply(3, Some(1), reply.try_clone().unwrap()).unwrap();
        mirror.watch(4, 2, watch.try_clone().unwrap());
        mirror.die();
        assert!(readable(&reply) && readable(&watch));
        assert_eq!(mirror.take_reply(3), Some(Err(BrowserCallError::Failed("browser helper exited".into()))));
        assert!(mirror.state(1).is_ok_and(|s| s.dead) && mirror.settled(2) == Ok(true));
        let kinds: Vec<_> = mirror.take_events().iter().map(|e| (e.page, e.kind)).collect();
        assert_eq!(kinds, [(1, BrowserEventKind::State), (2, BrowserEventKind::State), (1, BrowserEventKind::Dead), (2, BrowserEventKind::Dead)]);
    }

    #[test]
    fn closed_and_orphaned_pages_leave_and_say_so() {
        let mut mirror = Mirror::default();
        for page in 1..=3 { mirror.open(page, "file:///a", false); }
        mirror.apply(Push::Event { page: 2, event: PageEvent::Crashed, status: 9, load: 1 });
        assert_eq!(mirror.request_close(2), Ok(false), "a crashed page's helper still hosts it");
        mirror.apply(Push::Closed { page: 2, itself: false });
        mirror.die();
        assert_eq!(mirror.request_close(1), Ok(true));
        assert_eq!(mirror.request_close(3), Ok(true));
        assert!(mirror.request_close(3).is_err(), "gone");
        let closed: Vec<_> = mirror.take_events().iter().filter(|e| e.kind == BrowserEventKind::Closed).map(|e| e.page).collect();
        assert_eq!(closed, [2, 1, 3]);
        assert_eq!(mirror.sizes(), (0, 0, 0));
        assert!(!mirror.pending());
    }

    #[test]
    fn a_failed_start_ends_its_pages_with_the_message() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        let reply = eventfd();
        mirror.expect_reply(2, Some(1), reply.try_clone().unwrap()).unwrap();
        mirror.fail_start("The browser could not start.");
        assert!(readable(&reply));
        assert_eq!(mirror.take_reply(2), Some(Err(BrowserCallError::Failed("The browser could not start.".into()))));
        let edge = mirror.take_events().into_iter().find(|e| e.kind == BrowserEventKind::StartFailed);
        assert_eq!(edge.and_then(|e| e.message).as_deref(), Some("The browser could not start."));
        assert!(mirror.settled(1) == Ok(true) && mirror.state(1).is_ok_and(|s| s.dead));
    }

    fn confirm(prompt: u64) -> Push {
        let ask = Ask::Script { dialog: romacs_browser_proto::Dialog::Confirm, origin: "file://".into(), message: "Sure?".into(), default: String::new() };
        Push::Prompt { page: 1, prompt, ask }
    }

    #[test]
    fn a_prompt_fails_the_pages_calls_and_ends_its_load_wait() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.open(2, "file:///b", false);
        let (mine, other) = (eventfd(), eventfd());
        mirror.expect_reply(5, Some(1), mine.try_clone().unwrap()).unwrap();
        mirror.expect_reply(6, Some(2), other.try_clone().unwrap()).unwrap();
        assert_eq!(mirror.settled(1), Ok(false));
        mirror.apply(confirm(9));
        assert!(readable(&mine) && !readable(&other), "only the asking page's call fails");
        assert_eq!(mirror.take_reply(5), Some(Err(BrowserCallError::Asking(1))));
        assert_eq!(mirror.settled(1), Ok(true), "a load wait ends while the page asks");
        let prompt = mirror.take_events().into_iter().find(|e| e.kind == BrowserEventKind::Prompt).expect("a prompt event");
        assert!(prompt.fields.contains(&(":prompt", romacs_vm::BrowserField::Int(1))), "the session's id, not the helper's");
        let refused = eventfd();
        assert_eq!(mirror.expect_reply(7, Some(1), refused.try_clone().unwrap()), Ok(false), "a call made while the dialog is up is never sent");
        assert!(readable(&refused));
        assert_eq!(mirror.take_reply(7), Some(Err(BrowserCallError::NotSent(1))));
        assert_eq!(mirror.answered(1), Ok(9), "the answer goes to the helper's prompt");
        assert!(mirror.answered(1).is_err(), "answered once");
        assert_eq!(mirror.settled(1), Ok(false));
    }

    #[test]
    fn a_file_chooser_blocks_calls_until_answered() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        let reply = eventfd();
        mirror.expect_reply(5, Some(1), reply.try_clone().unwrap()).unwrap();
        let ask = Ask::File { mode: romacs_browser_proto::FileMode::Open, title: String::new(), default: String::new(), accept: vec![] };
        mirror.apply(Push::Prompt { page: 1, prompt: 2, ask });
        assert!(readable(&reply), "the call may wait on the chooser");
        assert_eq!(mirror.settled(1), Ok(false), "the load goes on");
        assert_eq!(mirror.expect_reply(6, Some(1), eventfd()), Ok(false), "new calls wait until the chooser is answered");
        assert_eq!(mirror.answered(1), Ok(2));
        assert_eq!(mirror.expect_reply(7, Some(1), eventfd()), Ok(true), "calls resume once answered");
    }

    #[test]
    fn a_gone_prompt_says_so_once_and_the_helpers_death_drops_the_rest() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.apply(confirm(3));
        mirror.apply(confirm(4));
        mirror.apply(Push::PromptGone { page: 1, prompt: 3 });
        mirror.apply(Push::PromptGone { page: 1, prompt: 3 });
        mirror.die();
        let gone: Vec<_> = mirror.take_events().into_iter().filter(|e| e.kind == BrowserEventKind::PromptGone).map(|e| e.fields).collect();
        assert_eq!(gone, [browser_prompts::gone_fields(1), browser_prompts::gone_fields(2)]);
        assert!(mirror.answered(2).is_err());
    }

    #[test]
    fn a_dead_helpers_prompts_name_nothing_in_the_next() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.apply(confirm(1));
        mirror.die();
        (mirror.gone, mirror.generation) = (None, mirror.generation + 1);
        mirror.open(2, "file:///b", false);
        let Push::Prompt { ask, .. } = confirm(1) else { unreachable!() };
        mirror.apply(Push::Prompt { page: 2, prompt: 1, ask });
        assert!(mirror.answered(1).is_err(), "the dead helper's prompt");
        assert_eq!(mirror.answered(2), Ok(1), "the new helper's, under a new id");
    }

    fn download(id: u32, received: i64, status: romacs_browser_proto::DownloadStatus) -> Push {
        Push::Download { page: 1, download: Download { id, url: "u".into(), path: "/p".into(), received, total: 10, speed: 0, status } }
    }

    #[test]
    fn a_downloads_changes_are_one_event_per_drain() {
        let mut mirror = Mirror::default();
        for received in 1..=5 { mirror.apply(download(2, received, romacs_browser_proto::DownloadStatus::Progress)); }
        assert!(mirror.pending());
        let events = mirror.take_events();
        assert_eq!(events.len(), 1);
        assert!(events[0].fields.contains(&(":received", romacs_vm::BrowserField::Int(5))), "the latest wins");
        assert!(events[0].fields.contains(&(":download", romacs_vm::BrowserField::Int(1))), "the session's id");
        assert_eq!(mirror.their_download(1), Ok(2));
        assert!(!mirror.pending());
    }

    #[test]
    fn the_helpers_death_interrupts_its_running_downloads() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.apply(download(2, 4, romacs_browser_proto::DownloadStatus::Progress));
        mirror.apply(download(3, 10, romacs_browser_proto::DownloadStatus::Complete));
        let _ = mirror.take_events();
        mirror.die();
        let ended: Vec<_> = mirror.take_events().into_iter().filter(|e| e.kind == BrowserEventKind::Download).map(|e| e.fields).collect();
        assert_eq!(ended.len(), 1, "the completed one is not running");
        assert!(ended[0].contains(&(":status", romacs_vm::BrowserField::Symbol("interrupted"))));
        assert!(mirror.their_download(1).is_err());
    }

    const POPUP: u64 = romacs_browser_proto::POPUP_BASE + 1;

    fn popup(opener: u64, page: u64) -> Push {
        Push::PopupOpened { opener, page, url: "https://id.example/auth".into(), disposition: PopupDisposition::Popup }
    }

    #[test]
    fn a_popup_is_its_openers_event_and_a_page_like_an_open() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.apply(popup(1, POPUP));
        mirror.apply(Push::State { page: POPUP, state: PageState { url: "https://id.example/auth".into(), title: "Sign in".into(), loading: true, ..PageState::default() } });
        let events = mirror.take_events();
        let kinds: Vec<_> = events.iter().map(|e| (e.page, e.kind)).collect();
        assert_eq!(kinds, [(POPUP, BrowserEventKind::State), (1, BrowserEventKind::Popup)]);
        assert_eq!(events[1].fields, [(":popup-page", BrowserField::Int(4_294_967_297)), (":url", BrowserField::Text("https://id.example/auth".into())),
                                      (":disposition", BrowserField::Symbol("popup"))]);
        assert_eq!(mirror.settled(POPUP), Ok(false), "its first load, serial 1, has not ended");
        mirror.apply(Push::Event { page: POPUP, event: PageEvent::LoadFinished, status: 200, load: FIRST_LOAD });
        assert_eq!(mirror.settled(POPUP), Ok(true));
        assert_eq!(mirror.load_serial(POPUP, true), Ok(2), "navigations count on from its first load");
        mirror.apply(confirm_on(POPUP, 4));
        assert!(mirror.take_events().iter().any(|e| e.page == POPUP && e.kind == BrowserEventKind::Prompt), "its prompts reach Lisp");
        mirror.apply(Push::Closed { page: POPUP, itself: true });
        let closed = mirror.take_events().pop().map(|e| (e.page, e.kind, e.fields));
        assert_eq!(closed, Some((POPUP, BrowserEventKind::Closed, vec![(":itself", BrowserField::Flag(true))])), "window.close() closes it alone");
        assert!(mirror.state(1).is_ok() && mirror.state(POPUP).is_err());
    }

    #[test]
    fn a_popup_dies_with_its_helper_and_a_page_the_session_closed_says_nothing_more() {
        let mut mirror = Mirror::default();
        mirror.open(1, "file:///a", false);
        mirror.open(2, "file:///b", false);
        mirror.apply(popup(1, POPUP));
        mirror.apply(Push::Closed { page: 2, itself: false });
        let closed = mirror.take_events().into_iter().find(|e| e.page == 2).map(|e| (e.kind, e.fields));
        assert_eq!(closed, Some((BrowserEventKind::Closed, vec![])));
        mirror.die();
        assert!(mirror.state(POPUP).is_ok_and(|s| s.dead) && mirror.settled(POPUP) == Ok(true));
    }

    fn confirm_on(page: u64, prompt: u64) -> Push {
        let Push::Prompt { ask, .. } = confirm(prompt) else { unreachable!() };
        Push::Prompt { page, prompt, ask }
    }

    #[test]
    fn document_counter_advances_and_stamps_queued_menus() {
        let mut mirror = Mirror::default();
        mirror.open(1, "https://a.example/", false);
        mirror.apply(Push::Document { page: 1, document: 1 });
        let _ = mirror.take_events();
        mirror.apply(Push::ContextMenu { page: 1, menu: romacs_browser_proto::ContextMenu { serial: 4, x: 10, y: 20, ..Default::default() } });
        mirror.apply(Push::Document { page: 1, document: 2 });
        mirror.apply(Push::State { page: 1, state: PageState { url: "https://a.example/?time=45".into(), ..PageState::default() } });
        assert_eq!(mirror.state(1).map(|s| s.document), Ok(2));
        let events = mirror.take_events();
        assert_eq!(events.len(), 2);
        assert_eq!(events[0].state.as_ref().map(|s| (s.url.as_str(), s.document)), Some(("https://a.example/?time=45", 2)));
        assert_eq!(events[1].kind, BrowserEventKind::ContextMenu);
        assert!(events[1].fields.contains(&(":document", BrowserField::Int(1))));
    }
}
