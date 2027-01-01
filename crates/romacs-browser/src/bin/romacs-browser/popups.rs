//! Pages a page opens: `window.open`, a `target="_blank"` link. Each is a
//! real popup browser CEF makes linked to its opener, so `window.opener`
//! (an OAuth login's `postMessage`) works, and windowless like every page.
//!
//! On the UI thread CEF asks first (`on_before_popup`): the helper gives
//! the page an id of its own, past the base the session gave it
//! (`Request::PopupIds`, else `POPUP_BASE`; the session's own stay below
//! it), enters it as opening, at its opener's size and hidden until
//! the session shows it, and hands CEF its client. Once CEF made it
//! (`on_after_created`) the session hears of it, then of anything else of
//! it; until then nothing of it is pushed ([`of_page`]). A popup CEF gave
//! up on before it was made, or whose opener closed first, leaves no trace.

use std::rc::Rc;
use std::sync::Arc;
use std::sync::atomic::AtomicU64;

use arc_swap::ArcSwap;
use cef::{Browser, BrowserSettings, Client, ImplBrowser, ImplBrowserHost, Registration, WindowInfo, WindowOpenDisposition};
use romacs_browser::adblock::{BlockerState, host_of_url};
use romacs_browser::loads::Loads;
use romacs_browser_proto::{POPUP_BASE, POPUP_LIMIT, PopupDisposition, Push};

use crate::state::{self, Helper, Life, Page, Profile};
use crate::{client, requests};

/// What CEF said of a page a page opens, until it is made.
pub struct Opening {
    pub opener: u64,
    /// CEF's id of the popup, within its opener's.
    pub popup_id: i32,
    pub url: String,
    pub disposition: PopupDisposition,
}

/// The page a push names, but for a popup's own `PopupOpened`.
pub fn of_page(push: &Push) -> Option<u64> {
    match push {
        Push::Navigation { page, .. }
        | Push::State { page, .. } | Push::Event { page, .. } | Push::Closed { page, .. } | Push::Prompt { page, .. }
        | Push::PromptGone { page, .. } | Push::Download { page, .. } | Push::Mailto { page, .. } | Push::ContextMenu { page, .. }
        | Push::Document { page, .. } => Some(*page),
        Push::Ready { .. } | Push::Reply { .. } | Push::PopupOpened { .. } | Push::PrivatePopupOpened { .. } => None,
    }
}

/// Where a popup of CEF's DISPOSITION is shown; `None` for one that is no
/// page (a save to disk, an ignored action).
fn disposition(disposition: WindowOpenDisposition) -> Option<PopupDisposition> {
    use cef::sys::cef_window_open_disposition_t as Wod;
    Some(match *disposition.as_ref() {
        Wod::CEF_WOD_NEW_POPUP => PopupDisposition::Popup,
        Wod::CEF_WOD_NEW_BACKGROUND_TAB => PopupDisposition::BackgroundTab,
        Wod::CEF_WOD_NEW_WINDOW | Wod::CEF_WOD_OFF_THE_RECORD => PopupDisposition::NewWindow,
        Wod::CEF_WOD_SAVE_TO_DISK | Wod::CEF_WOD_IGNORE_ACTION => return None,
        _ => PopupDisposition::ForegroundTab,
    })
}

/// What `on_before_popup` is told of a popup of OPENER.
pub struct Asked<'a> {
    pub opener: u64,
    pub popup_id: i32,
    pub url: String,
    pub disposition: WindowOpenDisposition,
    pub window: Option<&'a mut WindowInfo>,
    pub client: Option<&'a mut Option<Client>>,
    pub settings: Option<&'a mut BrowserSettings>,
}

/// CEF asks whether OPENER may open a popup: 0 lets it, made windowless
/// with its own client, 1 refuses (the helper ends, the opener closes,
/// or it is no page).
pub fn before(asked: Asked<'_>) -> ::std::os::raw::c_int {
    let Asked { opener, popup_id, url, disposition: wanted, window, client, settings } = asked;
    let (Some(disposition), Some(window), Some(client), Some(settings)) = (disposition(wanted), window, client, settings) else { return 1 };
    let host = Arc::new(ArcSwap::from_pointee(host_of_url(&url).unwrap_or_default()));
    let blocked = Arc::new(AtomicU64::new(0));
    let opening = Opening { opener, popup_id, url, disposition };
    let Some((page, private, painting, rules)) = state::with(|helper| helper.reserve_popup(opening, &host, &blocked)).flatten() else { return 1 };
    requests::make_windowless(window, settings, painting);
    *client = Some(client::client(page, private, rules, host, blocked));
    0
}

impl Helper {
    /// The pages pages open take ids from BASE + 1 on: a multiple of
    /// `POPUP_BASE` below `POPUP_LIMIT`, else the base stays.
    pub fn popup_ids(&mut self, base: u64) {
        if self.last_popup.is_multiple_of(POPUP_BASE) && base.is_multiple_of(POPUP_BASE) && (POPUP_BASE..POPUP_LIMIT).contains(&base) {
            self.last_popup = base;
        }
    }

    /// Enter OPENING's page, its main frame's HOST and BLOCKED count
    /// shared with its client: its id, whether it paints frames, and the
    /// blocker. `None` when the opener may open none.
    fn reserve_popup(&mut self, opening: Opening, host: &Arc<ArcSwap<String>>, blocked: &Arc<AtomicU64>)
                     -> Option<(u64, bool, state::Painting, Arc<ArcSwap<BlockerState>>)> {
        let opener = self.pages.get(&opening.opener).filter(|entry| matches!(entry.life, Life::Open(_)))?;
        // The ids of one base run out before the next base's.
        if self.ending || (self.last_popup + 1).is_multiple_of(POPUP_BASE) { return None }
        let private = matches!(opener.life, Life::Open(Profile::Private(_)));
        let loads = Loads::new(&opening.url, 1);
        let url = opening.url.clone();
        let entry = Page::new(Life::Opening(opening), url, loads, opener.viewport, true, Arc::clone(host), Arc::clone(blocked));
        self.last_popup += 1;
        let page = self.last_popup;
        self.pages.insert(page, entry);
        Some((page, private, self.painting(), self.blocker.state()))
    }

    /// Discard one aborted reservation, or all pending children when the
    /// opener closes. Drop the pages outside the state borrow.
    pub fn discard_popups(&mut self, opener: u64, id: Option<i32>) -> Vec<Page> {
        self.pages.extract_if(|_, entry| matches!(&entry.life, Life::Opening(p)
            if p.opener == opener && id.is_none_or(|id| id == p.popup_id)))
            .map(|(_, entry)| entry).collect()
    }

    /// CEF shares the opener's context for `window.open` and targeted links.
    /// Only publish a still-wanted popup, and only after its announcement
    /// went through. Otherwise its handles stay with the caller.
    fn made(&mut self, page: u64, handles: &mut Option<(Rc<Browser>, Option<Registration>)>) -> Option<String> {
        if self.ending { return None }
        let Life::Opening(opening) = &self.pages.get(&page)?.life else { return None };
        let Life::Open(profile) = &self.pages.get(&opening.opener)?.life else { return None };
        let profile = profile.clone();
        let Opening { opener, disposition, url, .. } = opening;
        let (opener, disposition, url) = (*opener, *disposition, url.clone());
        let push = match profile {
            Profile::Normal => Push::PopupOpened { opener, page, url: url.clone(), disposition },
            Profile::Private(_) => Push::PrivatePopupOpened { opener, page, url: url.clone(), disposition },
        };
        self.send(&push).ok()?;
        let entry = self.pages.get_mut(&page)?;
        let (browser, observer) = handles.take()?;
        entry.life = Life::Open(profile);
        (entry.browser, entry.observer, entry.dirty) = (Some(browser), observer, true);
        self.flush_page(page);
        Some(url)
    }
}

/// CEF made PAGE, a popup, as BROWSER: it starts hidden (the session shows
/// it once its surface is bound, so no paint is lost), gets its observer,
/// the session hears of it, and its scripts are readied. One not wanted
/// any more closes.
pub fn created(page: u64, browser: &Browser) {
    let Some(host) = browser.host() else {
        client::closed(page);
        return;
    };
    let wanted = state::with(|helper| helper.pages.get(&page).is_some_and(|entry| matches!(entry.life, Life::Opening(_)))) == Some(true);
    if !wanted {
        host.close_browser(1);
        return;
    }
    host.was_hidden(1);
    let observer = host.add_dev_tools_message_observer(Some(&mut client::observer(page)));
    let mut handles = Some((Rc::new(browser.clone()), observer));
    let Some(url) = state::with(|helper| helper.made(page, &mut handles)).flatten() else {
        host.close_browser(1);
        return;
    };
    crate::watch::settle(page, &host);
    let initial = host_of_url(&url).unwrap_or_default();
    requests::init_page_scripts(page, &url, &initial, false, &host);
    if !initial.is_empty() {
        crate::adblock_cef::prepare_cosmetics(page, &initial, &url, true);
    }
}
