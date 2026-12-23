//! Whether a surface shows a page's paints (`Request::Watched`), and so
//! how fast it paints.
//!
//! In a framed helper a page starts unwatched: an agent's page may never
//! be shown, yet must run, take input (`hold.rs` waits for a paint) and
//! give pictures. It paints slowly, and none of its paints is sent
//! ([`Helper::frames_for`]). Watched, it paints as its display keeps up,
//! first what it shows now, which no surface has yet. The page keeps the
//! answer from its first request on; its browser is told as soon as there
//! is one, whichever comes first. [`Upkeep::rate`] says every rate.

use cef::{BrowserHost, ImplBrowserHost, PaintElementType};
use romacs_browser::frames::Frames;
use romacs_browser::pace::Upkeep;

use crate::requests;
use crate::state::{self, Helper, Painting};

/// The rate a page is made with, watched by nothing yet; `None` leaves
/// CEF's own.
pub fn first_rate(painting: Painting) -> Option<i32> { Upkeep::default().rate(painting != Painting::Headless) }

/// A surface shows PAGE from now on, a new one perhaps, or none does.
pub fn set(page: u64, watched: bool) {
    state::with(|helper| helper.watch(page, watched));
    if let Some(host) = requests::host(page) {
        settle(page, &host);
    }
}

/// Have HOST, PAGE's browser, paint at the page's rate, and what its
/// surface lacks.
pub fn settle(page: u64, host: &BrowserHost) {
    set_rate(page, host);
    repaint(page, host);
}

/// Have HOST, PAGE's browser, paint at the page's rate. The one place it
/// changes once the page is open.
pub fn set_rate(page: u64, host: &BrowserHost) {
    if let Some(fps) = state::with(|helper| helper.rate(page)).flatten() {
        host.set_windowless_frame_rate(fps);
    }
}

/// Have HOST paint PAGE's view again, and its popup widget if one shows,
/// while a surface shows them.
pub fn repaint(page: u64, host: &BrowserHost) {
    let popup_shows = state::with(|helper| {
        helper.frames_for(page)?;
        Some(helper.pages.get(&page)?.popup.is_some())
    });
    let Some(popup_shows) = popup_shows.flatten() else { return };
    host.invalidate(PaintElementType::VIEW);
    if popup_shows {
        host.invalidate(PaintElementType::POPUP);
    }
}

impl Helper {
    /// Note whether PAGE is WATCHED. A page no longer watched keeps no
    /// software picture, which would go stale, nor a pending hide: the
    /// display drops a page's popup with its surface.
    fn watch(&mut self, page: u64, watched: bool) {
        let Some(entry) = self.pages.get_mut(&page) else { return };
        entry.upkeep = entry.upkeep.watching(watched);
        if !watched && let Some(frames) = &mut self.frames {
            frames.forget(page);
        }
    }

    fn rate(&self, page: u64) -> Option<i32> {
        self.pages.get(&page)?.upkeep.rate(self.frames.is_some())
    }

    /// The frame socket for PAGE's paints; `None` in a headless helper, and
    /// while no surface shows PAGE.
    pub fn frames_for(&mut self, page: u64) -> Option<&mut Frames> {
        self.pages.get(&page).filter(|entry| entry.upkeep.watched())?;
        self.frames.as_mut()
    }
}
