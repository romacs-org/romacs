//! Whether a surface shows a page's paints (`Request::Watched`), and so
//! how fast it paints.
//!
//! In a framed helper a page starts unwatched: an agent's page may never
//! be shown, yet must run, take input (`hold.rs` waits for a paint) and
//! give pictures. It paints at [`UNWATCHED_RATE`], and none of its paints
//! is sent ([`Helper::frames_for`]). Watched, it paints at [`FRAME_RATE`],
//! first what it shows now, which no surface has yet. The page keeps the
//! answer from its first request on; its browser is told as soon as there
//! is one, whichever comes first. A headless helper's pages keep CEF's rate.

use cef::{BrowserHost, ImplBrowserHost, PaintElementType, sys::cef_paint_element_type_t};
use romacs_browser::frames::Frames;

use crate::state::{self, Helper, Painting};

/// The most paints a second a watched page makes: a display's rate, and
/// what the frame socket is measured at.
const FRAME_RATE: i32 = 120;

/// The most paints a second a page no surface shows makes: enough that
/// held input and a picture wait a tenth of a second at most.
const UNWATCHED_RATE: i32 = 10;

/// How a page's browser is to paint.
struct Pace {
    rate: i32,
    /// What to paint again, shown nowhere yet.
    stale: &'static [cef_paint_element_type_t],
}

/// The most paints a second a page makes, WATCHED or not, in a helper
/// PAINTING so; `None` leaves CEF's own.
pub fn rate(painting: Painting, watched: bool) -> Option<i32> {
    (painting != Painting::Headless).then_some(if watched { FRAME_RATE } else { UNWATCHED_RATE })
}

/// A surface shows PAGE from now on, a new one perhaps, or none does.
pub fn set(page: u64, watched: bool) {
    let browser = state::with(|helper| helper.watch(page, watched)).flatten();
    if let Some(host) = browser.as_ref().and_then(cef::ImplBrowser::host) {
        settle(page, &host);
    }
}

/// Have HOST, PAGE's browser, paint as fast as PAGE now needs, and paint
/// what its surface lacks.
pub fn settle(page: u64, host: &BrowserHost) {
    let Some(Pace { rate, stale }) = state::with(|helper| helper.pace(page)).flatten() else { return };
    host.set_windowless_frame_rate(rate);
    for element in stale {
        host.invalidate(PaintElementType::from(*element));
    }
}

impl Helper {
    /// Note whether PAGE is WATCHED: its browser, once made. A page no
    /// longer watched keeps no software picture, which would go stale.
    fn watch(&mut self, page: u64, watched: bool) -> Option<cef::Browser> {
        let entry = self.pages.get_mut(&page)?;
        entry.watched = watched;
        if !watched && let Some(frames) = &mut self.frames {
            frames.forget(page);
        }
        entry.browser.clone()
    }

    fn pace(&self, page: u64) -> Option<Pace> {
        const VIEW: cef_paint_element_type_t = cef_paint_element_type_t::PET_VIEW;
        const POPUP: cef_paint_element_type_t = cef_paint_element_type_t::PET_POPUP;
        let entry = self.pages.get(&page)?;
        let rate = rate(self.painting(), entry.watched)?;
        let stale: &[_] = match (entry.watched, entry.popup) {
            (false, _) => &[],
            (true, None) => &[VIEW],
            (true, Some(_)) => &[VIEW, POPUP],
        };
        Some(Pace { rate, stale })
    }

    /// The frame socket for PAGE's paints; `None` in a headless helper, and
    /// while no surface shows PAGE.
    pub fn frames_for(&mut self, page: u64) -> Option<&mut Frames> {
        self.pages.get(&page).filter(|entry| entry.watched)?;
        self.frames.as_mut()
    }
}
