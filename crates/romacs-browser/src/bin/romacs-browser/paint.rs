//! A framed page's paints, and its popup widget's, on their way to the
//! frame socket: accelerated ones as DMA-BUFs (Linux only), software ones
//! as pixels
//! ([`send_software`]), the popup composed over the view by
//! `romacs_browser::frames`.
//!
//! A popup widget (an open `<select>` list, a date picker) is a second
//! surface CEF paints apart from the view: the helper keeps where its rect
//! places it, in device pixels, sends each of its paints there, and says
//! when it hides, for the display to draw it over the view and drop it.
//!
//! CEF lends each paint's DMA-BUF planes for the callback's length: the
//! helper sends duplicates of their descriptors beside the paint (the
//! kernel duplicates them as they cross), waits for the display's ack or
//! the bound, and returns, leaving CEF's descriptors open and CEF's. A
//! software paint's pixels are copied out before the callback returns.
//!
//! Each paint's end ([`settle`]) may ask more of CEF: another frame rate,
//! or, when the paint was skipped or late, its repaint a moment later, since
//! a page that stops changing paints no more by itself. A frame socket that
//! broke cannot be had again by this helper, so it hangs up its control
//! socket: the session then marks its pages dead and ends it.

#[cfg(target_os = "linux")]
use std::os::fd::BorrowedFd;
use std::os::raw::c_int;

// cef-rs's wrap macros name its traits and types unqualified.
use cef::*;
#[cfg(target_os = "linux")]
use cef::sys::cef_color_type_t;
use romacs_browser::frames::{Change, Outcome, Pixels};
use romacs_browser::pace::Element;
#[cfg(target_os = "linux")]
use romacs_browser_proto::frame;

use crate::{requests, state, watch};

wrap_task! {
    struct Repaint { page: u64 }
    impl Task {
        fn execute(&self) { repaint(self.page); }
    }
}

/// How long between looks at a paint the display has not acked: as long as
/// it waits for its GPU to copy one, after which it may end the stream.
const OVERDUE_MS: i64 = 1000;

wrap_task! {
    struct Overdue { page: u64, seq: u64 }
    impl Task {
        fn execute(&self) { overdue((self.page, self.seq)); }
    }
}

/// DRM's ARGB8888 and ABGR8888, as CEF's BGRA and RGBA name them in memory
/// order.
#[cfg(target_os = "linux")]
const AR24: u32 = u32::from_le_bytes(*b"AR24");
#[cfg(target_os = "linux")]
const AB24: u32 = u32::from_le_bytes(*b"AB24");

#[cfg(target_os = "linux")]
/// Send PAGE's paint INFO, if the helper has a frame socket and a surface
/// shows PAGE.
pub fn send(page: u64, info: &AcceleratedPaintInfo) {
    let Some((paint, fds)) = describe(page, info) else { return };
    let outcome = state::with(|helper| helper.frames_for(page).map(|frames| frames.paint(paint, &fds))).flatten();
    settle(page, Element::View, outcome);
}

#[cfg(target_os = "linux")]
/// Send INFO, a paint of PAGE's popup widget, at the place its rect gave;
/// none is sent for a popup not placed yet.
pub fn send_popup(page: u64, info: &AcceleratedPaintInfo) {
    let Some((paint, fds)) = describe(page, info) else { return };
    let outcome = state::with(|helper| {
        let rect = helper.pages.get(&page)?.popup?;
        let popup = frame::PopupPaint { x: rect.x, y: rect.y, paint };
        helper.frames_for(page).map(|frames| frames.popup(popup, &fds))
    });
    settle(page, Element::Popup, outcome.flatten());
}

/// Send PAGE's software paint, of its VIEW or else its popup widget:
/// WIDTH × HEIGHT BGRA pixels at BUFFER, which CEF lends for the
/// callback's length. A popup not placed yet is not sent.
pub fn send_software(page: u64, view: bool, buffer: *const u8, width: c_int, height: c_int) {
    let (Ok(width), Ok(height)) = (u32::try_from(width), u32::try_from(height)) else { return };
    let Some(len) = usize::try_from(width).ok().zip(usize::try_from(height).ok()).and_then(|(w, h)| w.checked_mul(h)?.checked_mul(4)) else { return };
    if buffer.is_null() || len == 0 {
        return;
    }
    // SAFETY: UNSAFE(CEF lends its pixels by raw pointer, whose lifetime no crate can know)
    // CEF's `OnPaint` gives BUFFER as WIDTH × HEIGHT × 4 bytes, readable
    // until the callback returns; the slice lives no longer than this
    // call, and `Frames::present` copies it out before returning.
    let bytes = unsafe { std::slice::from_raw_parts(buffer, len) };
    let Some(pixels) = Pixels::new(width, height, bytes) else { return };
    let outcome = state::with(|helper| {
        let change = if view {
            Change::View(pixels)
        } else {
            let rect = helper.pages.get(&page)?.popup?;
            Change::Popup { origin: (rect.x, rect.y), pixels }
        };
        helper.frames_for(page)?.present(page, change)
    });
    settle(page, Element::View, outcome.flatten());
}

/// Place PAGE's popup widget at RECT, CSS pixels as CEF gives it; a
/// software helper paints it there at once.
pub fn place_popup(page: u64, rect: (i32, i32, i32, i32)) {
    let outcome = state::with(|helper| {
        let entry = helper.pages.get_mut(&page)?;
        let placed = romacs_browser::view::device_rect(entry.viewport, rect);
        entry.popup = Some(placed);
        helper.frames_for(page)?.present(page, Change::Moved((placed.x, placed.y)))
    });
    settle(page, Element::View, outcome.flatten());
}

/// PAGE's popup widget closed: forget its place, and tell the display if
/// it shows PAGE.
pub fn hide_popup(page: u64) {
    let outcome = state::with(|helper| {
        helper.pages.get_mut(&page)?.popup = None;
        helper.frames_for(page)?.hide_popup(page)
    });
    settle(page, Element::View, outcome.flatten());
}

/// Do what OUTCOME, the end of a paint of PAGE's ELEMENT if there was one,
/// asks, outside the state's borrow: a broken frame socket is said, once,
/// and ends the helper by way of the session; any other end sets the page's
/// rate and posts its repaint as its upkeep says. A popup's hide ends as
/// the view, whose next paint it goes before.
fn settle(page: u64, element: Element, outcome: Option<Outcome>) {
    let Some(outcome) = outcome else { return };
    if let Outcome::Closed(reason) = &outcome {
        return closed(reason);
    }
    if outcome == Outcome::Late && let Some(paint) = state::with(|helper| helper.frames.as_ref()?.unacked()).flatten() {
        post_overdue(paint);
    }
    let due = state::with(|helper| {
        let entry = helper.pages.get_mut(&page)?;
        if let Outcome::TooLarge { width, height } = outcome && entry.oversized.insert((width, height)) {
            let limit = romacs_record::surface::MAX_REGION >> 20;
            eprintln!("frame-too-large: page {page}, {width}x{height} BGRA exceeds the {limit} MiB software frame limit, resize the view");
        }
        let (upkeep, due) = entry.upkeep.after(element, &outcome);
        entry.upkeep = upkeep;
        Some(due)
    });
    let Some(due) = due.flatten() else { return };
    if due.paced && let Some(host) = requests::host(page) {
        watch::set_rate(page, &host);
    }
    if let Some(delay) = due.repaint {
        post_repaint(page, delay);
    }
}

/// The frame socket broke for REASON.
fn closed(reason: &str) {
    eprintln!("frames-closed: {reason}; later paints are dropped");
    state::with(|helper| helper.hang_up());
}

/// Follow PAINT, which was late, to its ack or the socket's end: its page
/// may be hidden or closed by then, and no other paint to see the end.
fn overdue(paint: (u64, u64)) {
    match state::with(|helper| helper.frames.as_mut().map(|frames| frames.overdue(paint))).flatten() {
        Some(Ok(true)) => post_overdue(paint),
        Some(Err(Outcome::Closed(reason))) => closed(&reason),
        _ => {}
    }
}

fn post_overdue((page, seq): (u64, u64)) { cef::post_delayed_task(ThreadId::UI, Some(&mut Overdue::new(page, seq)), OVERDUE_MS); }

/// Make up for what PAGE's surface lacks: send its popup's hide if that is
/// still pending, then have CEF paint again what is owed longest, unless
/// the display is still behind; and post the next repaint.
fn repaint(page: u64) {
    let due = state::with(|helper| {
        // A software picture holds the popup already.
        let apart = helper.painting() == state::Painting::Accelerated;
        let entry = helper.pages.get_mut(&page)?;
        if entry.hold.hidden() {
            entry.upkeep = entry.upkeep.paused();
            return None;
        }
        let (upkeep, due) = entry.upkeep.repainting(apart && entry.popup.is_some());
        entry.upkeep = upkeep;
        Some((due?, helper.frames_for(page)?.retry_hide(page)))
    });
    let Some(((element, delay), hide)) = due.flatten() else { return };
    post_repaint(page, delay);
    if hide.is_some() {
        settle(page, Element::View, hide);
    } else if let Some(host) = requests::host(page) {
        host.invalidate(match element {
            Element::View => PaintElementType::VIEW,
            Element::Popup => PaintElementType::POPUP,
        });
    }
}

fn post_repaint(page: u64, delay: i64) { cef::post_delayed_task(ThreadId::UI, Some(&mut Repaint::new(page)), delay); }

#[cfg(target_os = "linux")]
/// INFO as a paint of PAGE and its planes' descriptors, borrowed from CEF
/// for as long as INFO is; `None` for a paint that names no plane, or a
/// format with no DRM fourcc.
fn describe(page: u64, info: &AcceleratedPaintInfo) -> Option<(frame::Paint, Vec<BorrowedFd<'_>>)> {
    let count = usize::try_from(info.plane_count).ok().filter(|count| (1..=frame::MAX_PLANES).contains(count))?;
    let format = match *info.format.as_ref() {
        cef_color_type_t::CEF_COLOR_TYPE_BGRA_8888 => AR24,
        cef_color_type_t::CEF_COLOR_TYPE_RGBA_8888 => AB24,
        _ => return None,
    };
    let (width, height) = (u32::try_from(info.extra.coded_size.width).ok()?, u32::try_from(info.extra.coded_size.height).ok()?);
    let planes = &info.planes[..count];
    if planes.iter().any(|plane| plane.fd < 0) {
        return None;
    }
    // SAFETY: UNSAFE(CEF lends raw descriptors, whose lifetime no crate can know)
    // CEF keeps them open until the callback that lent INFO returns, and
    // the borrows live no longer than INFO.
    let fds = planes.iter().map(|plane| unsafe { BorrowedFd::borrow_raw(plane.fd) }).collect();
    let planes = planes.iter().map(|plane| frame::Plane { stride: plane.stride, offset: plane.offset, size: plane.size }).collect();
    Some((frame::Paint { page, seq: 0, width, height, format, modifier: info.modifier, planes }, fds))
}
