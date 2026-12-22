//! A software helper's pictures: what CEF last painted of each page's
//! view and popup widget, the view with the popup copied over it as the
//! page's picture, and the region those pictures cross in.
//!
//! CEF paints in memory it lends for the callback's length; [`Pixels`]
//! borrows it and [`Software::apply`] copies it out at once. The popup is
//! composed here, at the producer, as the display composes a DMA-BUF one
//! (`external_frames/popup.rs`): copied over the view, clipped to it, no
//! blending. So a popup shows, moves and hides with no new paint of the
//! view, and `surface-frames` needs no popup of its own.
//!
//! Each page is its own producer, numbered as the page. The region holds
//! one picture until its paint is acked: the display may read it until
//! then. One paint at most is outstanding ([`super`]), so one region does
//! for every page, and it is free whenever a paint may go. A paint given up
//! on may be read still, so its region is left to it
//! ([`Software::abandon`]) and a new one mapped in its place: the display
//! reads the records in order, the old paint before the new map.
//!
//! The display knows a region once its map went, with or without a paint
//! after it. So the map goes again only when it did not go
//! ([`Software::mapped`]), and a picture put for a paint that did not go is
//! overwritten by the next.

use std::collections::HashMap;
use std::io;
use std::os::fd::BorrowedFd;

use romacs_browser_proto::frame;
use romacs_record::RegionWriter;
use romacs_record::surface::{MAX_REGION, PIXEL_BYTES, PixelFormat, RegionMap, ShmPaint};

/// The region's id. A map of it replaces the display's last.
const REGION: u64 = 1;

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

/// The region, and whether the display was told of it.
struct Region {
    writer: RegionWriter,
    capacity: usize,
    mapped: bool,
}

/// A paint ready to send, after the map of its region when the display has none.
pub(super) struct Prepared<'a> {
    pub map: Option<(RegionMap, BorrowedFd<'a>)>,
    pub paint: ShmPaint,
}

#[derive(Default)]
pub(super) struct Software {
    pages: HashMap<u64, Page>,
    region: Option<Region>,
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

    /// The region's paint was given up on: leave the region to it, and
    /// put the next picture in a new one.
    pub fn abandon(&mut self) { self.region = None; }

    /// The region's map went.
    pub fn mapped(&mut self) {
        if let Some(region) = &mut self.region {
            region.mapped = true;
        }
    }

    /// Put PAGE's picture in the region, which no paint holds, as paint
    /// SEQ; `None` when PAGE shows nothing or its picture is larger than a
    /// region may be.
    ///
    /// # Errors
    /// The system refused a new region.
    pub fn prepare(&mut self, page: u64, seq: u64) -> io::Result<Option<Prepared<'_>>> {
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
        if self.region.as_ref().is_none_or(|kept| kept.capacity < capacity) {
            self.region = Some(Region { writer: RegionWriter::create(capacity)?, capacity, mapped: false });
        }
        let Some(kept) = &mut self.region else { return Ok(None) };
        // Its last picture was acked, or never went.
        kept.writer.reset();
        let Some(span) = kept.writer.put(pixels) else { return Ok(None) };
        let paint = ShmPaint {
            producer: page, seq, region: REGION, offset: span.offset,
            width: view.width, height: view.height, stride: view.width * PIXEL_BYTES,
            format: PixelFormat::Bgra8Srgb,
        };
        let map = (!kept.mapped).then(|| (RegionMap { region: REGION, size: kept.capacity as u64 }, kept.writer.fd()));
        Ok(Some(Prepared { map, paint }))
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
