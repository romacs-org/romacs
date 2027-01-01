//! What the helper holds on CEF's UI thread: its end of the control socket
//! and of the frame socket, the pages and the CDP calls in flight.
//!
//! Everything here runs on the UI thread (the main thread, where CEF was
//! initialised), so the state is one thread-local. [`with`] borrows it
//! briefly: no CEF call is made while it is borrowed, because CEF may call
//! a handler back from inside one, and the handler borrows it too.

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::Write;
use std::rc::{Rc, Weak};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use arc_swap::ArcSwap;
use cef::{Browser, Registration, RequestContext};
use romacs_browser::adblock::fetch::Blocker;
use romacs_browser::control::Sender;
use romacs_browser::frames::Frames;
use romacs_browser::hold::{Event, Hold};
use romacs_browser::loads::{End, Loads};
use romacs_browser::pace::Upkeep;
use romacs_browser_proto::{PageEvent, PageState, Push, Request, Viewport};

use crate::adblock_cef::{InternalCall, PageCosmetics};

/// Only live pages own the private context. A popup takes its opener's
/// profile when made. A closing page cannot lend its profile again, even
/// while CEF still has a browser for it. `Rc` clones never enter CEF.
#[derive(Clone)]
pub enum Profile {
    Normal,
    Private(Rc<RequestContext>),
}

pub enum Life {
    Opening(crate::popups::Opening),
    Open(Profile),
    Closing,
}

/// One page the session opened, or a page opened (`popups.rs`).
pub struct Page {
    /// Retire the profile before releasing CEF handles can reenter us.
    pub life: Life,
    /// `None` until CEF made it.
    pub browser: Option<Rc<Browser>>,
    pub viewport: Viewport,
    pub state: PageState,
    /// The state changed since it was last pushed.
    pub dirty: bool,
    /// Keeps the page's `DevTools` observer registered.
    pub observer: Option<Registration>,
    /// Which of the loads the session asked for the main frame is at.
    pub loads: Loads,
    /// Whether its document takes input, or that waits for its paint.
    pub hold: Hold,
    /// Current main document and its frames' video evidence.
    pub video: crate::video::Documents,
    /// The session hid it.
    pub hidden: bool,
    pub pointer: crate::pointer::Pointer,
    /// Current main-frame host, shared lock-free with `TID_IO`.
    pub host: Arc<ArcSwap<String>>,
    /// Subresources blocked during the current document load.
    pub blocked_count: Arc<AtomicU64>,
    /// Per-page cosmetic & scriptlet registration state.
    pub cosmetics: PageCosmetics,
    /// What the page asks and waits on the session for (`prompts.rs`).
    pub prompts: Vec<crate::prompts::Pending>,
    /// The page's popup widget (an open `<select>` list), while it shows:
    /// where in the view, in device pixels.
    pub popup: Option<romacs_browser::view::DeviceRect>,
    /// Whether a surface shows its paints (`watch.rs`), how its display
    /// keeps up, and whether its repaint is posted (`paint.rs`).
    pub upkeep: Upkeep,
    /// Keep diagnostics deduplicated across changes of surface.
    pub oversized: HashSet<(u32, u32)>,
}

impl Page {
    /// A page at URL whose loads are LOADS, of VIEWPORT, HIDDEN or not,
    /// whose main frame's host and blocked subresources HOST and BLOCKED
    /// count for its requests.
    pub fn new(life: Life, url: String, loads: Loads, viewport: Viewport, hidden: bool, host: Arc<ArcSwap<String>>, blocked_count: Arc<AtomicU64>) -> Self {
        Page {
            browser: None, viewport, state: PageState { url, loading: true, ..PageState::default() }, dirty: true, observer: None,
            loads, hold: Hold::default(), video: crate::video::Documents::default(), hidden, pointer: crate::pointer::Pointer::default(), host, blocked_count, cosmetics: PageCosmetics::default(),
            life, prompts: Vec::new(), popup: None, upkeep: Upkeep::default(), oversized: HashSet::new(),
        }
    }

    /// Change the state with CHANGE.
    pub fn update(&mut self, change: impl FnOnce(&mut PageState)) {
        let before = self.state.clone();
        change(&mut self.state);
        self.dirty |= self.state != before;
    }

    /// A new main-frame document started at URL on HOST.
    pub fn start_document(&mut self, url: &str, host: String) -> u64 {
        self.loads.started(url);
        self.blocked_count.store(0, Ordering::Relaxed);
        self.host.store(Arc::new(host));
        self.pointer.focused = None;
        // Nor is a button down on it.
        self.pointer.buttons = 0;
        self.update(|state| state.editable_focus = false);
        self.video.current += 1;
        self.dirty = true;
        self.video.current
    }

    /// The address became URL: the end that makes, if any.
    pub fn address_changed(&mut self, url: &str) -> Option<End> {
        if self.loads.is_blank(url) { return None }
        let end = self.loads.address(&self.state.url, url);
        self.update(|state| url.clone_into(&mut state.url));
        end
    }

    /// The session asked for URL as serial LOAD: whether it waits for the
    /// page's scripts, so that CEF is not to load it yet.
    pub fn navigate(&mut self, load: u32, url: &str) -> bool {
        let waits = self.loads.navigate(load, url);
        if waits { self.update(|state| url.clone_into(&mut state.url)); }
        waits
    }

    /// The page is to close: teardown callbacks load nothing more in it.
    pub fn begin_close(&mut self) -> Life {
        self.loads.close();
        std::mem::replace(&mut self.life, Life::Closing)
    }
}

pub struct Helper {
    control: Sender,
    diagnostics: File,
    /// The frame socket, in a framed helper; a headless one paints nowhere.
    pub frames: Option<Frames>,
    pub pages: HashMap<u64, Page>,
    pub private: Weak<RequestContext>,
    /// CDP message id → (page, the session's request id).
    pub calls: HashMap<i32, (u64, u64)>,
    /// Internal CDP message ids owned by helper subsystems (not Lisp's `calls`).
    pub internal_calls: HashMap<i32, InternalCall>,
    /// Shared lock-free ad-blocker and its background refresh worker.
    pub blocker: Arc<Blocker>,
    /// Why the last configuration the session sent it was refused.
    pub config_error: Option<String>,
    next_call: i32,
    last_interaction: u64,
    /// The downloads under way (`downloads.rs`).
    pub downloads: romacs_browser::downloads::Downloads<Rc<cef::DownloadItemCallback>>,
    /// A flush of dirty pages is posted and not yet run.
    pub flush_posted: bool,
    /// The session asked the helper to end; it does once no page is left.
    pub ending: bool,
    /// Last popup id, initially the base assigned by `Request::PopupIds`.
    pub last_popup: u64,
}

thread_local! {
    static HELPER: RefCell<Option<Helper>> = const { RefCell::new(None) };
}

/// Install the UI thread's state.
pub fn install(control: Sender, diagnostics: File, frames: Option<Frames>) {
    let helper = Helper {
        control,
        diagnostics,
        frames,
        pages: HashMap::new(),
        private: Weak::new(),
        calls: HashMap::new(),
        internal_calls: HashMap::new(),
        blocker: Arc::new(Blocker::new(Arc::new(crate::adblock_cef::post_reprepare_all))),
        config_error: None,
        next_call: 0,
        last_interaction: 0,
        downloads: romacs_browser::downloads::Downloads::default(),
        flush_posted: false,
        ending: false,
        last_popup: romacs_browser_proto::POPUP_BASE,
    };
    HELPER.with(|cell| *cell.borrow_mut() = Some(helper));
}

/// Take the state back, ending it.
pub fn remove() -> Option<Helper> { HELPER.with(|cell| cell.borrow_mut().take()) }

/// Run F on the state, `None` before it is installed or after it is removed.
/// F must not call into CEF.
pub fn with<R>(f: impl FnOnce(&mut Helper) -> R) -> Option<R> {
    HELPER.with(|cell| cell.borrow_mut().as_mut().map(f))
}

/// Only the accelerated sink accepts a borrowed GPU texture. Both
/// visible modes ask CEF for a frame rate (`watch.rs`).
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Painting {
    Headless,
    Software,
    Accelerated,
}

impl Helper {
    /// Fresh across all pages, including after a prompt or menu is gone.
    pub fn next_interaction(&mut self) -> u64 {
        self.last_interaction += 1;
        self.last_interaction
    }

    pub fn diagnostic(&self, message: std::fmt::Arguments<'_>) {
        let _ = writeln!(&self.diagnostics, "{message}");
    }

    pub fn painting(&self) -> Painting {
        match &self.frames {
            None => Painting::Headless,
            Some(frames) if frames.is_software() => Painting::Software,
            Some(_) => Painting::Accelerated,
        }
    }

    /// Push to the session. A session that is gone is noticed by the reader
    /// thread, which ends the helper; a push it misses is no loss.
    pub fn push(&mut self, push: &Push) { let _ = self.send(push); }

    /// Push to the session, saying whether it went: what waits on its
    /// answer must not wait on a push that never left. Nothing of a page
    /// the session has not heard of yet goes (`Life::Opening`).
    pub fn send(&mut self, push: &Push) -> std::io::Result<()> {
        if crate::popups::of_page(push).is_some_and(|page| self.pages.get(&page).is_some_and(|entry| matches!(entry.life, Life::Opening(_)))) {
            return Err(std::io::Error::other("the session has not heard of the page yet"));
        }
        self.control.send(push)
    }

    /// Tell the session this helper is of no more use: it reads the end
    /// of the control socket, marks every page dead, so each can be loaded
    /// again in a new helper, and asks this one to end.
    pub fn hang_up(&self) { self.control.hang_up(); }

    /// A fresh CDP message id.
    pub fn call_id(&mut self) -> i32 {
        self.next_call = self.next_call.checked_add(1).unwrap_or(1);
        self.next_call
    }

    /// Push PAGE's state if it changed, sending any new document counter first.
    pub fn flush_page(&mut self, page: u64) {
        let Some(entry) = self.pages.get_mut(&page).filter(|entry| entry.dirty) else { return };
        entry.dirty = false;
        let document = (entry.video.current != entry.video.sent).then_some(entry.video.current);
        let navigation = Push::Navigation { page, count: entry.loads.navigations, error: entry.loads.error.clone() };
        let push = Push::State { page, state: entry.state.clone() };
        self.push(&navigation);
        if let Some(document) = document && self.send(&Push::Document { page, document }).is_ok()
            && let Some(entry) = self.pages.get_mut(&page) {
            entry.video.sent = document;
        }
        self.push(&push);
    }

    /// Push every changed page's state.
    pub fn flush(&mut self) {
        self.flush_posted = false;
        let mut dirty: Vec<u64> = self.pages.iter().filter(|(_, entry)| entry.dirty).map(|(page, _)| *page).collect();
        dirty.sort_unstable();
        for page in dirty {
            self.flush_page(page);
        }
    }

    /// Push EVENT of PAGE, after the page's state so the session reads the
    /// state the event ends, with the serial of the load it ends.
    pub fn event(&mut self, page: u64, event: PageEvent, status: i64) {
        let Some(load) = self.pages.get(&page).map(|entry| entry.loads.started_load()) else { return };
        self.event_of(page, event, status, load);
    }

    /// Push EVENT of PAGE, after its state, for the load serial LOAD.
    fn event_of(&mut self, page: u64, event: PageEvent, status: i64, load: u32) {
        self.flush_page(page);
        self.push(&Push::Event { page, event, status, load });
    }

    /// Have STEP tell PAGE's loads what happened, and push the end that
    /// makes, if any. With no newer load asked for, the page is done
    /// loading: the state pushed before the end says so, as CEF's own word
    /// comes after it.
    pub fn step(&mut self, page: u64, step: impl FnOnce(&mut Page) -> Option<End>) {
        let Some(entry) = self.pages.get_mut(&page) else { return };
        let Some(end) = step(entry) else { return };
        if end.idle {
            entry.update(|state| {
                state.loading = false;
                if end.event == PageEvent::LoadFinished { state.progress = 1.0; }
            });
        }
        self.event_of(page, end.event, end.status, end.load);
    }

    /// Fail PAGE's calls in flight with WHY: their answers will not come.
    pub fn fail_calls(&mut self, page: u64, why: &str) {
        let failed: Vec<i32> = self.calls.iter().filter(|(_, (of, _))| *of == page).map(|(id, _)| *id).collect();
        for id in failed {
            if let Some((_, request)) = self.calls.remove(&id) {
                self.push(&Push::Reply { request, ok: false, result: why.to_owned() });
            }
        }
        self.internal_calls.retain(|_, call| call.page() != page);
        if let Some(entry) = self.pages.get_mut(&page) {
            entry.cosmetics.reset();
        }
    }

    /// EVENT happened to PAGE: the input its hold lets go.
    pub fn step_hold(&mut self, page: u64, event: Event) -> Vec<Request> {
        let Some(entry) = self.pages.get_mut(&page) else { return Vec::new() };
        let given;
        (entry.hold, given) = std::mem::take(&mut entry.hold).step(event);
        given
    }

    /// The buttons down on PAGE before ACTION, now updated to after it.
    pub fn buttons(&mut self, page: u64, action: romacs_browser_proto::Mouse) -> u32 {
        self.pages.get_mut(&page).map_or(0, |entry| {
            let held = entry.pointer.buttons;
            entry.pointer.buttons = crate::pointer::held_after(held, action);
            held
        })
    }

    /// Forget PAGE, now gone: fail its calls, say its prompts are gone and
    /// that it closed, and whether by itself: made, and closed with neither
    /// the session nor the helper's end asking. The page is returned so
    /// that the caller refuses its prompts and drops it, and its CEF
    /// references, outside the borrow.
    pub fn closed(&mut self, page: u64) -> Option<Page> {
        if let Some(frames) = &mut self.frames {
            frames.forget(page);
        }
        let entry = self.pages.remove(&page);
        self.fail_calls(page, &format!("page {page} closed"));
        if let Some(entry) = &entry && !matches!(entry.life, Life::Opening(_)) {
            if entry.browser.is_none() && matches!(entry.life, Life::Open(_)) {
                self.diagnostic(format_args!("romacs-browser: CEF could not create browser for page {page}"));
            }
            self.prompts_gone(page, &entry.prompts);
            let itself = entry.browser.is_some() && !matches!(entry.life, Life::Closing) && !self.ending;
            self.push(&Push::Closed { page, itself });
        }
        entry
    }
}
