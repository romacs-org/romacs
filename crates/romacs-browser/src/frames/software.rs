//! A software helper's pictures: what CEF last painted of each page's
//! view and popup widget, the view with the popup copied over it as the
//! page's picture, and the two regions those pictures cross in.
//!
//! CEF paints in memory it lends for the callback's length; [`Pixels`]
//! borrows it and [`Software::apply`] copies it out at once. The popup is
//! composed here, at the producer, as the display composes a DMA-BUF one
//! (`external_frames/popup.rs`): copied over the view, clipped to it, no
//! blending. So a popup shows, moves and hides with no new paint of the
//! view, and `surface-frames` needs no popup of its own.
//!
//! Each page is its own producer, numbered as the page. A region holds one
//! picture until its paint is acked, late or not: the display may read it
//! until then. Regions are shared by every page, so a page that closes
//! leaves only its pictures to forget.

use std::collections::HashMap;
use std::io;
use std::os::fd::BorrowedFd;

use romacs_browser_proto::frame;
use romacs_record::RegionWriter;
use romacs_record::surface::{MAX_REGION, PIXEL_BYTES, PixelFormat, RegionMap, ShmPaint};

/// How many regions pictures cross in.
const SLOTS: usize = 2;

/// CEF's pixels as it lends them: WIDTH × HEIGHT, 4 bytes each in BGRA
/// order, premultiplied, rows tightly packed from the top.
#[derive(Clone, Copy, Debug)]
pub struct Pixels<'a> {
    width: u32,
    height: u32,
    bytes: &'a [u8],
}

impl<'a> Pixels<'a> {
    /// BYTES as a WIDTH × HEIGHT picture; `None` for an empty one or a
    /// length that is not its size.
    #[must_use]
    pub fn new(width: u32, height: u32, bytes: &'a [u8]) -> Option<Self> {
        let len = usize::try_from(frame_len(width, height)?).ok()?;
        (width > 0 && height > 0 && bytes.len() == len).then_some(Self { width, height, bytes })
    }
}

/// What happened to a page's picture.
#[derive(Clone, Copy, Debug)]
pub enum Change<'a> {
    /// CEF painted the view.
    View(Pixels<'a>),
    /// CEF painted the popup widget, at ORIGIN in the view's device pixels.
    Popup { origin: (i32, i32), pixels: Pixels<'a> },
    /// The popup widget moved to this origin.
    Moved((i32, i32)),
    /// The popup widget closed.
    Hidden,
}

/// One picture, owned.
#[derive(Default)]
struct Picture {
    width: u32,
    height: u32,
    bytes: Vec<u8>,
}

impl Picture {
    fn copy(&mut self, pixels: Pixels<'_>) {
        (self.width, self.height) = (pixels.width, pixels.height);
        self.bytes.clear();
        self.bytes.extend_from_slice(pixels.bytes);
    }
}

/// What CEF last painted of one page.
#[derive(Default)]
struct Page {
    view: Option<Picture>,
    popup: Option<(Picture, (i32, i32))>,
}

/// A region and the paint, (page, seq), it holds until acked.
struct Slot {
    region: RegionWriter,
    capacity: usize,
    pending: Option<(u64, u64)>,
}

/// A paint ready to send, after the map of its region when that is new.
pub(super) struct Prepared {
    pub map: Option<RegionMap>,
    pub paint: ShmPaint,
}

#[derive(Default)]
pub(super) struct Software {
    pages: HashMap<u64, Page>,
    slots: [Option<Slot>; SLOTS],
    /// The view with the popup over it, before it goes to a region.
    scratch: Vec<u8>,
}

impl Software {
    /// Apply CHANGE to PAGE; whether its picture now shows something new.
    pub fn apply(&mut self, page: u64, change: Change<'_>) -> bool {
        let entry = self.pages.entry(page).or_default();
        match change {
            Change::View(pixels) => entry.view.get_or_insert_default().copy(pixels),
            Change::Popup { origin, pixels } => {
                let (picture, at) = entry.popup.get_or_insert_with(|| (Picture::default(), origin));
                picture.copy(pixels);
                *at = origin;
            }
            Change::Moved(origin) => match &mut entry.popup {
                Some((_, at)) if *at != origin => *at = origin,
                _ => return false,
            },
            Change::Hidden => {
                if entry.popup.take().is_none() {
                    return false;
                }
            }
        }
        entry.view.is_some()
    }

    /// Forget PAGE's pictures.
    pub fn forget(&mut self, page: u64) { self.pages.remove(&page); }

    /// A region no paint holds.
    pub fn free_slot(&self) -> Option<usize> { self.slots.iter().position(|slot| slot.as_ref().is_none_or(|slot| slot.pending.is_none())) }

    /// The paint (producer, seq) was acked: its region is free.
    pub fn acked(&mut self, ack: (u64, u64)) {
        for slot in self.slots.iter_mut().flatten().filter(|slot| slot.pending == Some(ack)) {
            slot.pending = None;
            slot.region.reset();
        }
    }

    /// The descriptor of SLOT's region, to send with its map.
    ///
    /// # Panics
    /// SLOT holds no region: [`Software::prepare`] made it.
    pub fn region_fd(&self, slot: usize) -> BorrowedFd<'_> {
        self.slots[slot].as_ref().map(|slot| slot.region.fd()).expect("a prepared slot has a region")
    }

    /// Put PAGE's picture in SLOT, free, as paint SEQ; `None` when PAGE
    /// shows nothing or its picture is larger than a region may be.
    ///
    /// # Errors
    /// The system refused a new region.
    pub fn prepare(&mut self, slot: usize, page: u64, seq: u64) -> io::Result<Option<Prepared>> {
        let Some(entry) = self.pages.get(&page) else { return Ok(None) };
        let Some(view) = &entry.view else { return Ok(None) };
        let Some(len) = frame_len(view.width, view.height).filter(|len| *len <= MAX_REGION) else { return Ok(None) };
        let capacity = usize::try_from(len.next_multiple_of(8)).map_err(io::Error::other)?;
        let pixels = match &entry.popup {
            Some((popup, origin)) => {
                compose(view, popup, *origin, &mut self.scratch);
                &self.scratch[..]
            }
            None => &view.bytes[..],
        };
        let region = slot as u64 + 1;
        let fresh = self.slots[slot].as_ref().is_none_or(|kept| kept.capacity < capacity);
        if fresh {
            self.slots[slot] = Some(Slot { region: RegionWriter::create(capacity)?, capacity, pending: None });
        }
        let Some(kept) = self.slots[slot].as_mut() else { return Ok(None) };
        let Some(span) = kept.region.put(pixels) else { return Ok(None) };
        let paint = ShmPaint {
            producer: page, seq, region, offset: span.offset,
            width: view.width, height: view.height, stride: view.width * PIXEL_BYTES,
            format: PixelFormat::Bgra8Srgb,
        };
        Ok(Some(Prepared { map: fresh.then_some(RegionMap { region, size: capacity as u64 }), paint }))
    }

    /// SLOT's picture went as PAGE's paint SEQ: it is held until acked.
    pub fn sent(&mut self, slot: usize, page: u64, seq: u64) {
        if let Some(slot) = self.slots[slot].as_mut() {
            slot.pending = Some((page, seq));
        }
    }
}

/// Bytes of a WIDTH × HEIGHT picture.
fn frame_len(width: u32, height: u32) -> Option<u64> { u64::from(width).checked_mul(u64::from(height))?.checked_mul(u64::from(PIXEL_BYTES)) }

/// VIEW with POPUP copied over it at ORIGIN, clipped to VIEW, into OUT.
fn compose(view: &Picture, popup: &Picture, origin: (i32, i32), out: &mut Vec<u8>) {
    out.clear();
    out.extend_from_slice(&view.bytes);
    let Some(clip) = frame::clip(origin, (popup.width, popup.height), (view.width, view.height)) else { return };
    let row = |width: u32, x: u32, y: u32| (y as usize * width as usize + x as usize) * PIXEL_BYTES as usize;
    let len = clip.size.0 as usize * PIXEL_BYTES as usize;
    for line in 0..clip.size.1 {
        let from = row(popup.width, clip.source.0, clip.source.1 + line);
        let to = row(view.width, clip.target.0, clip.target.1 + line);
        out[to..to + len].copy_from_slice(&popup.bytes[from..from + len]);
    }
}

#[cfg(test)]
mod tests;
