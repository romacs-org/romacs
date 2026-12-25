//! The afterglow of a selection: a list's selected row has its whole box in
//! the frame that says so, and the box it just left stays where it was, on
//! its row, and fades.
//!
//! Render-thread state beside the frames, driven by explicit times: a
//! committed frame is compared with what was last drawn of the same frame
//! (`observe`), and each draw asks for the glows to draw under its boxes
//! (`of`), which are no part of the frame: its text and its kept picture
//! never change for one. The window's clock (`motion`) draws until a draw
//! finds none left.
//!
//! What glows is one box a window, one that was drawn, and only while its
//! row is there still: the rows both frames show say how far the text
//! scrolled, and that far off its own row must read as it did. In any doubt
//! there is no glow.
use romacs_display_protocol::display_rows::{DisplayRow, FrameRow, RowExtra, RowId, RowKind};
use romacs_display_protocol::frame_glyphs::{FrameGlyphBuffer, GlyphRowRole, TextBlock};
use romacs_display_protocol::frame_time::EventTime;
use romacs_display_protocol::{Color, DisplayWindowId, Rect};
use rustc_hash::FxHashMap;
use std::sync::Arc;

use super::motion_clock::Motion;

/// How much of the light of the box's fill a glow starts with.
const FILL: f32 = 0.28;
/// How far a glow's outline starts from the ground toward the box's, as the
/// eye sees it: light alone would show a bright one on a dark ground half
/// as strong as a selection, and a dark one on a light ground hardly at all.
const EDGE: f32 = 0.16;
/// How long it lasts, in seconds.
const LASTS: f32 = 0.09;
/// The columns a list may mark its selected row in, before what it says.
const MARKS: f32 = 8.0;

/// A row of text, and where it is.
#[derive(Clone)]
struct Line {
    origin: (f32, f32),
    row: Arc<DisplayRow>,
}

/// The box a selection left, what it lies on, and when it was left.
#[derive(Clone)]
struct Glow {
    block: TextBlock,
    ground: Color,
    since: EventTime,
}

/// A window's selected box as a frame shows it, the rows it is among, and
/// what glows beside it.
#[derive(Clone)]
struct Shown {
    block: TextBlock,
    lines: Arc<[Line]>,
    glow: Option<Glow>,
}

/// A window's selection as last committed, and as last drawn.
struct Seen {
    now: Shown,
    drawn: Option<Shown>,
}

#[derive(Default)]
pub(crate) struct Afterglow {
    /// The windows of each frame that show a selection, by frame id.
    frames: FxHashMap<u64, Vec<Seen>>,
    unfocused: bool,
    occluded: bool,
}

impl Afterglow {
    /// Note the selections of FRAME, committed at NOW, and what each leaves
    /// glowing.
    pub(crate) fn observe(&mut self, frame: &FrameGlyphBuffer, now: EventTime) {
        let id = frame.frame_placement.frame().get();
        let mut last = self.frames.remove(&id).unwrap_or_default();
        let glows = frame.afterglow && !self.unfocused && !self.occluded;
        let seen: Vec<Seen> = alone(frame).map(|&block| {
            let lines = lines_of(frame, block.window);
            let drawn = last.iter_mut().find(|last| last.now.block.window == block.window).and_then(|last| last.drawn.take());
            let glow = drawn.as_ref().filter(|_| glows).and_then(|drawn| drawn.glow_beside(&block, &lines, now));
            let glow = glow.map(|glow| glow.on_its_card(frame));
            Seen { now: Shown { block, lines, glow }, drawn }
        }).collect();
        if !seen.is_empty() { self.frames.insert(id, seen); }
    }

    /// A draw begins at NOW: a glow nobody would see any more is over.
    pub(crate) fn draw_at(&mut self, now: EventTime) {
        for seen in self.frames.values_mut().flatten() {
            if seen.now.glow.as_ref().is_some_and(|glow| !glow.seen_at(now)) { seen.now.glow = None; }
        }
    }

    /// The glows of frame ID at NOW, to draw under its selections.
    pub(crate) fn of(&self, id: u64, now: EventTime) -> Vec<TextBlock> {
        self.frames.get(&id).into_iter().flatten().filter_map(|seen| Some(seen.now.glow.as_ref()?.at(now))).collect()
    }

    /// A draw showed the frames DRAWN alone: nobody waits for a glow unseen,
    /// and a box unseen, as a popup's before it fades in, leaves none.
    pub(crate) fn note_drawn(&mut self, drawn: impl Fn(u64) -> bool) {
        for (&id, seen) in &mut self.frames {
            for seen in seen {
                if !drawn(id) { seen.now.glow = None; }
                seen.drawn = drawn(id).then(|| seen.now.clone());
            }
        }
    }

    /// Frame ID is gone.
    pub(crate) fn forget(&mut self, id: u64) { self.frames.remove(&id); }

    pub(super) fn motion(&self) -> Motion {
        let glows = self.frames.values().flatten().any(|seen| seen.now.glow.is_some());
        if glows { Motion::one_shot() } else { Motion::default() }
    }

    /// No glow, and none from what was shown: motion was turned off.
    pub(crate) fn settle(&mut self) { self.frames.clear(); }

    pub(crate) fn focus(&mut self, focused: bool) {
        self.unfocused = !focused;
        if focused { return; }
        for seen in self.frames.values_mut().flatten() {
            seen.now.glow = None;
            if let Some(drawn) = &mut seen.drawn { drawn.glow = None; }
        }
    }

    pub(crate) fn occlude(&mut self, occluded: bool) {
        self.occluded = occluded;
        if occluded { self.note_drawn(|_| false); }
    }
}

impl Shown {
    /// What glows at NOW beside BLOCK, the selection of the next frame among
    /// its LINES, after this was drawn: the box this was, when BLOCK is
    /// elsewhere, or what glowed beside this still.
    fn glow_beside(&self, block: &TextBlock, lines: &[Line], now: EventTime) -> Option<Glow> {
        let place = |block: &TextBlock| (block.clip, block.base, block.selected.map(|selected| selected.buffer));
        if place(&self.block) != place(block) { return None; }
        let down = scrolled(&self.lines, lines)?;
        let left = self.follow(&self.block, down, lines)?;
        let at = |block: &TextBlock| (block.bounds.x, block.bounds.y);
        // Where it is on the screen still, the list went by under it.
        if !near(at(&left), at(block)) && !near(at(&self.block), at(block)) { return Some(Glow { block: left, ground: left.base, since: now }); }
        let glow = self.glow.as_ref().filter(|_| near((0.0, down), (0.0, 0.0)))?;
        Some(Glow { block: self.follow(&glow.block, down, lines)?, ..*glow })
    }

    /// BLOCK, on lines of this, DOWN on the screen among LINES; none when a
    /// line it was on is not there, or reads otherwise.
    fn follow(&self, block: &TextBlock, down: f32, lines: &[Line]) -> Option<TextBlock> {
        let bounds = block.bounds;
        let on = |line: &&Line| {
            let (top, bottom) = line.row.extent;
            let middle = line.origin.1 + f32::midpoint(top, bottom);
            bounds.y < middle && middle < bounds.bottom()
        };
        let stays = |line: &Line| lines.iter().any(|new| near((line.origin.0, line.origin.1 + down), new.origin) && reads_as(&line.row, &new.row));
        let mut under = self.lines.iter().filter(on).peekable();
        under.peek()?;
        under.all(stays).then_some(TextBlock { bounds: Rect { y: bounds.y + down, ..bounds }, ..*block })
    }
}

impl Glow {
    /// The share of it left at NOW.
    fn left(&self, now: EventTime) -> f32 {
        let left = (1.0 - now.saturating_since(self.since).as_secs_f32() / LASTS).max(0.0);
        left * left
    }

    /// Whether it differs at NOW from what it lies on.
    fn seen_at(&self, now: EventTime) -> bool {
        let glow = self.at(now);
        let levels = |color: Color| [color.r, color.g, color.b].map(Color::linear_component_to_srgb_u8);
        [glow.fill, glow.edge].into_iter().flatten().any(|color| levels(mixed(self.ground, color, color.a)) != levels(self.ground))
    }

    /// It at NOW.
    fn at(&self, now: EventTime) -> TextBlock {
        let left = self.left(now);
        let fill = self.block.fill.map(|color| Color { a: color.a * FILL * left, ..color });
        let edge = self.block.edge.map(|color| Color { a: color.a * light_of(self.ground, color, EDGE * left), ..color });
        TextBlock { fill, edge, rail: None, selected: None, ..self.block }
    }

    /// It on the card of FRAME it lies on, if one with a fill: that says what
    /// state the card is in, so the glow has none.
    fn on_its_card(self, frame: &FrameGlyphBuffer) -> Self {
        let glow = &self.block;
        let (x, y) = (glow.bounds.x + glow.bounds.width / 2.0, glow.bounds.y + glow.bounds.height / 2.0);
        let on = |card: &&TextBlock| {
            let b = &card.bounds;
            card.window == glow.window && card.depth == glow.depth && card.selected.is_none()
                && b.x <= x && x <= b.right() && b.y <= y && y <= b.bottom()
        };
        let Some(ground) = frame.blocks.iter().filter(on).find_map(|card| card.fill) else { return self };
        Self { block: TextBlock { fill: None, ..self.block }, ground, ..self }
    }
}

/// PART of the way from A to B, in light.
fn mixed(a: Color, b: Color, part: f32) -> Color {
    let mix = |a: f32, b: f32| a + (b - a) * part;
    Color { r: mix(a.r, b.r), g: mix(a.g, b.g), b: mix(a.b, b.b), a: a.a }
}

/// How much of INK's light over GROUND's looks PART of the way to INK: the
/// display mixes light, and the eye sees steps as sRGB has them.
fn light_of(ground: Color, ink: Color, part: f32) -> f32 {
    let seen = mixed(ground.linear_to_srgb(), ink.linear_to_srgb(), part).srgb_to_linear();
    let way = |to: Color| [to.r - ground.r, to.g - ground.g, to.b - ground.b];
    let along = |by: [f32; 3]| by.into_iter().zip(way(ink)).map(|(a, b)| a * b).sum::<f32>();
    let whole = along(way(ink));
    if whole > 0.0 { along(way(seen)) / whole } else { 0.0 }
}

/// The selections of FRAME, one a window: of two, neither glows.
fn alone(frame: &FrameGlyphBuffer) -> impl Iterator<Item = &TextBlock> {
    let selected = || frame.blocks.iter().filter(|block| block.selected.is_some());
    selected().filter(move |block| selected().filter(|other| other.window == block.window).count() == 1)
}

/// The rows of WINDOW's text in FRAME.
fn lines_of(frame: &FrameGlyphBuffer, window: DisplayWindowId) -> Arc<[Line]> {
    frame.rows.rows().filter_map(|row| match row {
        FrameRow::Placed(row) if row.window == window && row.role == GlyphRowRole::Text => Some(Line { origin: row.origin, row: Arc::clone(&row.row) }),
        _ => None,
    }).collect()
}

fn near(a: (f32, f32), b: (f32, f32)) -> bool { (a.0 - b.0).abs() < 0.5 && (a.1 - b.1).abs() < 0.5 }

/// Whether A and B read the same, in whatever colours.
fn reads_as(a: &Arc<DisplayRow>, b: &Arc<DisplayRow>) -> bool { Arc::ptr_eq(a, b) || said(a).eq(said(b)) }

/// What ROW says and where, but what its being selected may change: the
/// stretch that fills its line, and the signs in its first columns, as a bar.
fn said(row: &DisplayRow) -> impl Iterator<Item = (u32, Option<char>, Option<&RowExtra>)> {
    row.glyphs.iter().filter_map(|glyph| {
        let ch = if glyph.kind == RowKind::Char { char::from_u32(glyph.ch) } else { None };
        let marks = glyph.x < MARKS * glyph.width && ch.is_some_and(|ch| !ch.is_alphanumeric());
        (glyph.kind != RowKind::Stretch && !marks).then(|| (glyph.x.to_bits(), ch, row.extra(glyph)))
    })
}

/// How far down the text went from the lines OLD to NEW, as every row of
/// both that is known by its id says: nothing when there is none, and none
/// when they disagree or went sideways.
fn scrolled(old: &[Line], new: &[Line]) -> Option<f32> {
    let known = |lines: &[Line]| {
        let mut at: FxHashMap<RowId, Option<(f32, f32)>> = FxHashMap::default();
        for line in lines.iter().filter(|line| line.row.id.lasts()) {
            // Of rows alike none tells where it went.
            at.entry(line.row.id).and_modify(|at| *at = None).or_insert(Some(line.origin));
        }
        at
    };
    let old = known(old);
    let mut down = None;
    for (id, at) in known(new) {
        let Some(((x, y), (was_x, was_y))) = at.zip(old.get(&id).copied().flatten()) else { continue };
        let by = *down.get_or_insert(y - was_y);
        if !near((x, y), (was_x, was_y + by)) { return None; }
    }
    Some(down.unwrap_or(0.0))
}

#[cfg(test)]
mod tests;
