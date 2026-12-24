//! The tails of boxes that move from row to row (`Slide`): a list's
//! selected row is on its new row in the frame that says so, and only what
//! trails it catches up.
//!
//! Render-thread state beside the frames, driven by explicit times: a
//! committed frame is compared with the last of the same frame (`observe`),
//! and each draw asks for the tails to draw under its boxes (`of`), which
//! are no part of the frame: its text and its kept picture never change for
//! one. The window's clock (`motion`) draws until a draw finds none left.
//!
//! A tail starts only where a box is known to have been on screen: the same
//! window, buffer, text area and theme, one such box in the window, and the
//! rows both frames show saying together how far the text scrolled between.
use romacs_display_protocol::display_rows::{FrameRow, RowId};
use romacs_display_protocol::frame_glyphs::{FrameGlyphBuffer, GlyphRowRole, Tail, TextBlock};
use romacs_display_protocol::frame_time::EventTime;
use romacs_display_protocol::{Color, DisplayWindowId, Rect};
use romacs_motion::Trail;
use rustc_hash::{FxHashMap, FxHashSet};
use std::time::Duration;

use super::motion_clock::Motion;

/// How strong the fill of a soft tail is beside its box's.
const SOFT: f32 = 0.45;

/// A window's box as its last frame showed it, the rows it was among, and
/// what it trails.
struct Seen {
    block: TextBlock,
    /// Where each row with an identity was.
    rows: FxHashMap<RowId, (f32, f32)>,
    /// Whether the box has been drawn since it came up.
    shown: bool,
    trail: Trail,
    /// The fill of the row the trail comes from.
    left: Option<Color>,
}

#[derive(Default)]
pub(crate) struct BoxTails {
    /// The windows of each frame that show such a box, by frame id.
    frames: FxHashMap<u64, Vec<Seen>>,
    /// What the trails' times are since.
    start: Option<EventTime>,
    unfocused: bool,
    occluded: bool,
}

impl BoxTails {
    /// Note the boxes of FRAME, committed at NOW, and what each trails.
    pub(crate) fn observe(&mut self, frame: &FrameGlyphBuffer, now: EventTime) {
        let id = frame.frame_placement.frame().get();
        let last = self.frames.remove(&id).unwrap_or_default();
        let still = self.unfocused || self.occluded;
        let now = now.saturating_since(*self.start.get_or_insert(now));
        let seen: Vec<Seen> = alone(frame).map(|&block| {
            let rows = rows_of(frame, block.window);
            let last = last.iter().find(|last| last.block.window == block.window);
            let trail = last.filter(|_| !still).map_or_else(Trail::default, |last| last.moved_to(&block, &rows, now));
            // A tail is the colour of the row it is over: in the new row's it
            // would say that the old one had changed.
            let left = last.and_then(|last| if last.stays(&block) { last.left } else { last.block.fill });
            Seen { block, rows, shown: last.is_some_and(|last| last.shown), trail, left }
        }).collect();
        if !seen.is_empty() { self.frames.insert(id, seen); }
    }

    /// A draw begins at NOW, SCALE device pixels to a logical one: a tail
    /// with less than one left is over.
    pub(crate) fn draw_at(&mut self, now: EventTime, scale: f32) {
        let Some(start) = self.start else { return };
        let now = now.saturating_since(start);
        for seen in self.frames.values_mut().flatten() {
            if seen.trail.behind_at(now).abs() * scale < 1.0 { seen.trail = Trail::default(); }
        }
    }

    /// The tails of frame ID at NOW, to draw under its boxes.
    pub(crate) fn of(&self, id: u64, now: EventTime) -> Vec<TextBlock> {
        let (Some(seen), Some(start)) = (self.frames.get(&id), self.start) else { return vec![] };
        let now = now.saturating_since(start);
        seen.iter().filter_map(|seen| tail(&seen.block, seen.left, seen.trail.behind_at(now))).collect()
    }

    /// A draw showed the frames DRAWN alone: nobody waits for a tail unseen,
    /// and from a box unseen, as a popup's before it fades in, none starts.
    pub(crate) fn note_drawn(&mut self, drawn: impl Fn(u64) -> bool) {
        for (&id, seen) in &mut self.frames {
            for seen in seen {
                seen.shown = drawn(id);
                if !seen.shown { seen.trail = Trail::default(); }
            }
        }
    }

    /// Frame ID is gone.
    pub(crate) fn forget(&mut self, id: u64) { self.frames.remove(&id); }

    pub(super) fn motion(&self) -> Motion {
        let moving = self.frames.values().flatten().any(|seen| seen.trail != Trail::default());
        if moving { Motion::one_shot() } else { Motion::default() }
    }

    /// No tail, and none from what was shown: motion was turned off.
    pub(crate) fn settle(&mut self) { self.frames.clear(); }

    pub(crate) fn focus(&mut self, focused: bool) {
        self.unfocused = !focused;
        if !focused { self.frames.values_mut().flatten().for_each(|seen| seen.trail = Trail::default()); }
    }

    pub(crate) fn occlude(&mut self, occluded: bool) {
        self.occluded = occluded;
        if occluded { self.note_drawn(|_| false); }
    }
}

impl Seen {
    /// Whether BLOCK is this box on the same row still.
    fn stays(&self, block: &TextBlock) -> bool {
        self.block.slide.zip(block.slide).is_some_and(|(was, is)| (was.buffer, was.row) == (is.buffer, is.row))
    }

    /// What the box trails at NOW as BLOCK, of the same window, among ROWS.
    fn moved_to(&self, block: &TextBlock, rows: &FxHashMap<RowId, (f32, f32)>, now: Duration) -> Trail {
        let (Some(was), Some(is)) = (self.block.slide, block.slide) else { return Trail::default() };
        let here = |block: &TextBlock| (block.clip, block.base);
        if !self.shown || was.buffer != is.buffer || here(&self.block) != here(block) { return Trail::default(); }
        if self.stays(block) { return self.trail; }
        let Some(scrolled) = scrolled(&self.rows, rows) else { return Trail::default() };
        let old = Rect { y: self.block.bounds.y + scrolled, ..self.block.bounds };
        let sides = |b: &Rect| if is.across { (b.x, b.right()) } else { (b.y, b.bottom()) };
        let ((from, to), (start, end)) = (sides(&old), sides(&block.bounds));
        // Tiles of one line stand side by side.
        if is.across && !(old.y < block.bounds.bottom() && block.bounds.y < old.bottom()) { return Trail::default(); }
        // The side it left last: its first one going on, its last going back.
        let by = if start > from { start - from } else { end - to };
        self.trail.moved(by, (to - from).max(end - start), now)
    }
}

/// The boxes of FRAME that slide, one a window: of two, neither does.
fn alone(frame: &FrameGlyphBuffer) -> impl Iterator<Item = &TextBlock> {
    let sliding = || frame.blocks.iter().filter(|block| block.slide.is_some());
    sliding().filter(move |block| sliding().filter(|other| other.window == block.window).count() == 1)
}

/// Where each row of WINDOW's text in FRAME is, by its identity; the rows
/// that share one are left out.
fn rows_of(frame: &FrameGlyphBuffer, window: DisplayWindowId) -> FxHashMap<RowId, (f32, f32)> {
    let mut rows = FxHashMap::default();
    let mut shared = FxHashSet::default();
    for row in frame.rows.rows() {
        let FrameRow::Placed(row) = row else { continue };
        if row.window != window || row.role != GlyphRowRole::Text || !row.row.id.lasts() { continue; }
        if rows.insert(row.row.id, row.origin).is_some() { shared.insert(row.row.id); }
    }
    rows.retain(|id, _| !shared.contains(id));
    rows
}

/// How far down the text went from one frame's rows to the next one's, as
/// every row of both says; none when they show no row in common, disagree,
/// or went sideways.
fn scrolled(old: &FxHashMap<RowId, (f32, f32)>, new: &FxHashMap<RowId, (f32, f32)>) -> Option<f32> {
    let mut kept = new.iter().filter_map(|(id, &(x, y))| old.get(id).map(|&(was_x, was_y)| (x - was_x, y - was_y)));
    let (across, down) = kept.next()?;
    let agrees = |(x, y): (f32, f32)| (x - across).abs() < 0.5 && (y - down).abs() < 0.5;
    (across.abs() < 0.5 && kept.all(agrees)).then_some(down)
}

/// What BLOCK leaves BEHIND it of the row it LEFT, from the middle of its
/// box, which covers that end; none when that is nothing or has no fill.
fn tail(block: &TextBlock, left: Option<Color>, behind: f32) -> Option<TextBlock> {
    let slide = block.slide.filter(|_| behind != 0.0)?;
    let mut fill = left?;
    if slide.tail == Tail::Soft { fill.a *= SOFT; }
    let stretched = |start: f32, size: f32| {
        let middle = start + size / 2.0;
        (if behind > 0.0 { start - behind } else { middle }, behind.abs() + size / 2.0)
    };
    let mut bounds = block.bounds;
    if slide.across { (bounds.x, bounds.width) = stretched(bounds.x, bounds.width); }
    else { (bounds.y, bounds.height) = stretched(bounds.y, bounds.height); }
    Some(TextBlock { bounds, fill: Some(fill), edge: None, rail: None, slide: None, ..*block })
}

#[cfg(test)]
mod tests;
