//! Walk the whole window's text in order, from the start of its first
//! line. Even before window-start we need the width of earlier rows for
//! word breaks, tab stops and stretches.

mod visual;
mod prefix;
pub(super) fn prefix_width(scripts: &Prefixes, chrome: &Chrome<'_>, frame: &FrameGlyphBuffer, row: usize, wrap: bool, last: f32) -> f32 {
    prefix::items(scripts, chrome, frame, row, wrap, last, false).iter().map(|(_, width)| width).sum()
}

use super::script::{Prefixes, Scripts};
use super::{WordBreaks, shown_advance, shown_at, shown_rise, shows_box};
use crate::chrome::Chrome;
use crate::fringe::RowMarks;
use crate::wrap::{AT_ROW_TOP, Baseline};
use crate::{BoxStep, CursorRect, Glyphs, Metrics, Shown, advance, box_step, color, edges, escaped, face_at,
            glyph, ink, publish_selected_glyph, px, relief_strips, set_glyph_box_edges, settle_row,
            shows_glyphs, tree};
use romacs_display_protocol::{BoxVerticalEdges as Edges, CharCell, Color, FaceId, FrameGlyphBuffer,
                              FrameGlyphBuilder, ImageId, ImageSourceRect, Px, Rect, StretchLook, SurfaceId};
use romacs_font::FontResolver;
use romacs_layout_input::{Face, InlineImage, LineWrap, PointPlace, Row, Sides, Stretch, StretchWidth, WindowEnd, WindowSnapshot};

/// Position on the row under construction. X includes the gutter X0 and
/// excludes CONTINUED, the width of earlier rows of this line. CUT is
/// the unscrolled position of the right truncation glyph when present.
struct Pen {
    start: usize,
    x0: f32,
    x: f32,
    y: f32,
    height: f32,
    hpos: usize,
    shift: f32,
    continued: f32,
    cut: Option<f32>,
    continuation: bool,
    drawing: bool,
}

impl Pen {
    fn reset(&mut self, gutter: f32, top: f32, height: f32) {
        (self.x0, self.x, self.y, self.height, self.hpos) = (gutter, gutter, top, height, 0);
    }

    /// The cursor sits on the leftmost glyph if its position is hidden.
    fn cursor_x(&self, x: f32) -> f32 {
        if let Some(cut) = self.cut { cut - self.shift }
        else if x < self.x0 + self.shift { self.x0 }
        else { x - self.shift }
    }

    fn place(&self, x: f32, right: u16, (left, eol): (bool, bool)) -> PointPlace {
        PointPlace { coverage: romacs_layout_input::RowCoverage::Sides, rtl_width: None, x: self.cursor_x(x), line_x: x + self.continued, gutter: self.x0, right: right.into(),
                     truncated_left: left, truncated_right: self.cut.is_some(), at_eol: eol }
    }
}

/// Glyphs settle on one baseline at a row's end. Box runs and composed
/// sequences continue through a row break.
struct Ink {
    first: usize,
    settle: bool,
    baseline: Baseline,
    images: Vec<(usize, f32)>,
    box_open: bool,
    inside: usize,
    cluster_rise: (f32, f32),
}

impl Ink {
    fn mark_stretch(&mut self, mark: usize, item: &Character<'_>) {
        if matches!(item.shown, Shown::Stretch(romacs_layout_input::StretchWidth::Sized { .. })) {
            self.images.push((mark, item.ascent));
        }
    }
}

#[derive(Default)]
struct Cursor {
    rect: Option<CursorRect>,
    /// Point inside a sequence shows on its first glyph.
    composed: (f32, f32, Option<u32>),
    /// On this row, point scrolled off the left awaits the first glyph in view.
    first_in_view: Option<usize>,
    /// It shows on something as tall as itself, with no room.
    own: bool,
}

/// Where a line's rows end on the right.
#[derive(Clone, Copy)]
struct LineEnds {
    /// The right edge, inside the line's room.
    inner: f32,
    /// The last place for text, left of the mark of a row that goes on.
    last_x: f32,
    /// The width of the mark of a row scrolled off its start.
    dollar: f32,
}

struct Walk<'a> {
    chrome: &'a Chrome<'a>,
    /// The faces' metrics with the window's spacing; CHROME's are without.
    metrics: Vec<Metrics>,
    prefixes: Prefixes,
    room: ink::Room,
    mode: LineWrap,
    direction: Option<bool>,
    point_line: usize,
    special: char,
    left_glyph: char,
    /// The room beside and around the line, and what it leaves.
    sides: Sides,
    ends: LineEnds,
    breaks: WordBreaks,
    pen: Pen,
    ink: Ink,
    cursor: Cursor,
    end: WindowEnd,
    marks: Vec<RowMarks>,
}

type LaidOut = (WindowEnd, Vec<RowMarks>, Option<CursorRect>);

/// Break and paint rows up to the bottom of the area, inclusive of the
/// first position on a continuation just below it.
pub(super) fn layout(chrome: &Chrome<'_>, frame: &mut FrameGlyphBuilder<'_>, resolver: &mut FontResolver, padding: ink::Room,
                     no_font: &romacs_layout_input::NoFont) -> Result<LaidOut, String> {
    let snapshot = chrome.snapshot;
    let text = &snapshot.text.utf8;
    let mut start = line_start(text, snapshot.start_byte);
    let mut walk = Walk::new(chrome, frame, padding, start);
    let mut scripts = Scripts::new(&snapshot.faces, no_font);
    walk.prefixes = scripts.prefixes(snapshot, resolver)?;
    for line in text[start..].split('\n') {
        if walk.pen.drawing && walk.top() >= chrome.area.height && start < text.len() { break; }
        let script = scripts.window(snapshot, start, line, resolver)?;
        walk.direct(frame, script.as_ref().map(|s| s.levels.rtl()));
        walk.prefix(frame, start, false);
        if let Some(script) = script {
            if !walk.visual(frame, resolver, line, &script)? { break; }
        } else if !walk.plain(frame, resolver, start, line) { break; }
        let end = start + line.len();
        if end == text.len() { break; }
        walk.starting(end, '\n');
        if walk.top() >= chrome.area.height { break; }
        walk.end.end = end + 1;
        if snapshot.point_byte == end && walk.direction.is_none() { walk.end_of_line(false); }
        walk.newline(frame, end);
        start = end + 1;
    }
    walk.finish(frame);
    // The cursor is as tall as its row less the room.
    let (_, room) = roomy(snapshot, (0.0, 1.0));
    let above = f32::from(snapshot.spacing.above);
    let rect = walk.cursor.rect.map(|(x, y, width, height, ascent, cell, rtl)| {
        if height < room || walk.cursor.own { (x, y, width, height, ascent, cell, rtl) }
        else { (x, y + above, width, height - room + 1.0, ascent, cell, rtl) }
    });
    Ok((walk.end, walk.marks, rect))
}

impl Walk<'_> {
    fn plain(&mut self, frame: &mut FrameGlyphBuilder<'_>, resolver: &mut FontResolver, start: usize, line: &str) -> bool {
        let snapshot = self.chrome.snapshot;
        let mut stretches = snapshot.stretches[snapshot.stretches.partition_point(|s| s.byte < start)..].iter().peekable();
        let mut images = snapshot.images[snapshot.images.partition_point(|i| i.byte < start)..].iter().peekable();
        self.breaks = WordBreaks { row: start, continued: None, next: None, done: false, boxes: self.breaks.boxes, box_open: false };
        for (offset, ch) in line.char_indices() {
            let byte = start + offset;
            let starting = self.starting(byte, ch);
            if self.pen.drawing && self.top() >= self.chrome.area.height { return false; }
            if self.pen.drawing || starting { self.end.end = byte + ch.len_utf8(); }
            let at_point = (self.pen.drawing || starting) && byte == snapshot.point_byte;
            let stretch = stretches.next_if(|s| s.byte == byte);
            let image = images.next_if(|i| i.byte == byte);
            // Beyond truncation, only point's x on this line still counts.
            if self.pen.cut.is_some() && !(self.pen.drawing && self.pen.start >= self.point_line && byte < snapshot.point_byte) {
                if at_point { self.truncated_point(self.metrics[0].0); }
                continue;
            }
            let character = self.character(frame, byte, ch, stretch, image);
            self.place(frame, resolver, &character, starting, at_point);
        }
        true
    }
}

/// An image's height is its own, and so is a stretch's of a given one.
fn own_height(shown: &Shown) -> bool {
    matches!(shown, Shown::Image(_) | Shown::Stretch(StretchWidth::Sized { .. }))
}

/// A glyph's ascent and height with the window's room above and below it.
fn roomy(snapshot: &WindowSnapshot, (ascent, height): (f32, f32)) -> (f32, f32) {
    let romacs_layout_input::Spacing { above, below } = snapshot.spacing;
    if Px(height) == Px(0.0) { return (ascent, height); }
    (ascent + f32::from(above), f32::from(above) + height + f32::from(below))
}

fn line_start(text: &str, byte: usize) -> usize {
    text[..byte].rfind('\n').map_or(0, |at| at + 1)
}

fn shift(snapshot: &WindowSnapshot, point_line: usize, line: usize) -> f32 {
    px::of(if line == point_line { snapshot.hscroll.point_row } else { snapshot.hscroll.rows })
}

impl<'a> Walk<'a> {
    fn new(chrome: &'a Chrome<'a>, frame: &FrameGlyphBuffer, padding: ink::Room, start: usize) -> Self {
        let snapshot = chrome.snapshot;
        let area = chrome.area;
        let point_line = line_start(&snapshot.text.utf8, snapshot.point_byte);
        let mode = if snapshot.hscroll.is_zero() { snapshot.wrap } else { LineWrap::Truncate };
        let [truncation, continuation] = snapshot.chrome.line_glyphs;
        let left_glyph = truncation.unwrap_or('$');
        let special = if mode == LineWrap::Truncate { left_glyph } else { continuation.unwrap_or('\\') };
        // Fringes carry the indicators when present. Otherwise reserve
        // their glyphs' widths in the text area (GNU display_line).
        let metrics: Vec<Metrics> = chrome.metrics.iter().map(|&(ascent, height, cell, space)| {
            let (ascent, height) = roomy(snapshot, (ascent, height));
            (ascent, height, cell, space)
        }).collect();
        let (ascent, height, cell, _) = metrics[0];
        let width = |ch| advance(frame, FaceId::new(chrome.face_base), ch, cell);
        let dollar = if snapshot.chrome.left_fringe == 0 { width(left_glyph) } else { 0.0 };
        let boxes = shows_box(&snapshot.faces, &snapshot.text);
        let x0 = chrome.text_left(start);
        let sides = chrome.sides(start);
        let drawing = start == snapshot.start_byte;
        Self {
            prefixes: vec![], chrome, metrics, room: ink::Room::of(&snapshot.chrome, padding), mode, direction: None, point_line, special, left_glyph,
            sides, ends: LineEnds { inner: 0.0, last_x: 0.0, dollar },
            breaks: WordBreaks { row: start, continued: None, next: None, done: mode != LineWrap::Word, boxes, box_open: false },
            pen: Pen { start: snapshot.start_byte, x0, x: x0, y: f32::from(sides.top) - px::of(snapshot.vscroll_px), height, hpos: 0,
                       shift: shift(snapshot, point_line, start), continued: 0.0, cut: None, continuation: !drawing, drawing },
            ink: Ink { first: frame.rows.len(), settle: false, baseline: Baseline::default(), images: vec![], box_open: false, inside: 0, cluster_rise: (ascent, height) },
            cursor: Cursor::default(),
            end: WindowEnd { id: snapshot.id, end: snapshot.start_byte, visible_end: snapshot.start_byte,
                             body_height: area.height, rows: vec![], visual_spans: vec![], origin_y: area.y, point: None },
            marks: vec![],
        }
    }

    /// The line the pen is on reads in DIRECTION. The reading end reserves
    /// its mark on the left in RTL paragraphs.
    fn direct(&mut self, frame: &FrameGlyphBuffer, direction: Option<bool>) {
        let rtl = direction == Some(true);
        self.direction = direction;
        let inner = self.chrome.area.width - f32::from(self.sides.right);
        let chrome = &self.chrome.snapshot.chrome;
        let width = |ch| advance(frame, FaceId::new(self.chrome.face_base), ch, self.metrics[0].2);
        let (start, end) = if rtl { (chrome.right_fringe, chrome.left_fringe) } else { (chrome.left_fringe, chrome.right_fringe) };
        self.ends = LineEnds {
            inner,
            last_x: inner - if end == 0 { width(self.special) } else { 0.0 },
            dollar: if start == 0 { width(self.left_glyph) } else { 0.0 },
        };
    }

    /// A window start inside a nonempty row waits for its first character
    /// to decide where the row above broke.
    fn starting(&mut self, byte: usize, ch: char) -> bool {
        let snapshot = self.chrome.snapshot;
        if self.pen.drawing || byte < snapshot.start_byte { return false; }
        if Px(self.pen.x) != Px(self.pen.x0) && ch != '\n' { return true; }
        self.pen.drawing = true;
        self.pen.reset(self.chrome.text_left(byte), -px::of(snapshot.vscroll_px), self.metrics[0].1);
        false
    }

    fn newline(&mut self, frame: &mut FrameGlyphBuilder<'_>, byte: usize) {
        let snapshot = self.chrome.snapshot;
        if self.pen.drawing {
            if self.chrome.area.height > 0.0
                && let Ok(i) = snapshot.text.extends.binary_search_by_key(&byte, |e| e.byte) {
                self.extend(frame, snapshot.text.extends[i].face.0);
            }
            self.finish_row(frame, byte + 1, Break::Newline);
            if self.direction.is_none() && let Some(place) = self.end.point.as_mut().filter(|_| self.pen.start <= snapshot.point_byte && snapshot.point_byte <= byte) {
                place.truncated_right = self.pen.cut.is_some();
            }
            self.pen.start = byte + 1;
        }
        self.ink.box_open = false;
        let pen = &mut self.pen;
        pen.continuation = false;
        let above = std::mem::replace(&mut self.sides, self.chrome.sides(byte + 1));
        let between = f32::from(above.bottom) + f32::from(self.sides.top);
        pen.reset(self.chrome.text_left(byte + 1), pen.y + pen.height + between, self.metrics[0].1);
        pen.shift = shift(snapshot, self.point_line, byte + 1);
        pen.continued = 0.0;
        pen.cut = None;
    }

    fn finish(&mut self, frame: &mut FrameGlyphBuilder<'_>) {
        let snapshot = self.chrome.snapshot;
        let len = snapshot.text.utf8.len();
        if self.direction.is_none() && snapshot.point_byte == len && self.end.end == len { self.end_of_line(self.pen.start == len); }
        if self.direction.is_none() && let Some(place) = self.end.point.as_mut().filter(|_| self.pen.start <= snapshot.point_byte) {
            place.truncated_right |= self.pen.cut.is_some();
        }
        if self.end.end == len {
            if self.pen.y < self.chrome.area.height && let Some(extend) = snapshot.text.extends.last().filter(|e| e.byte == len) {
                self.extend(frame, extend.face.0);
            }
            // The final row holds the text's end position too.
            self.finish_row(frame, len + 1, Break::End);
        }
    }

    /// The extend face fills the row beyond the text up to the area's edge.
    fn extend(&self, frame: &mut FrameGlyphBuilder<'_>, face: u32) {
        let pen = &self.pen;
        let area = self.chrome.area;
        let (from, to) = if self.direction == Some(true) {
            (pen.x0, (self.ends.inner - (pen.x - pen.x0) + pen.shift).min(self.ends.inner))
        } else { ((pen.x - pen.shift).max(pen.x0), self.ends.inner) };
        if pen.cut.is_none() && pen.y < area.height && pen.y + pen.height > 0.0 && to > from {
            let fill = color(self.chrome.snapshot.faces[face as usize].background);
            let top = area.y + pen.y;
            frame.add_stretch((area.x + from, top, frame.slot_row(top)), (to - from, pen.height), fill,
                              FaceId::new(self.chrome.face_base + face), StretchLook::default());
        }
    }

    /// Full visibility is measured before settling a row's baselines.
    /// The left truncation glyph is added after settling, on this row.
    fn finish_row(&mut self, frame: &mut FrameGlyphBuilder<'_>, next: usize, kind: Break) {
        let top = self.top();
        let (pen, ink, chrome) = (&mut self.pen, &mut self.ink, self.chrome);
        let area = chrome.area;
        let under = if kind == Break::Wrap { 0.0 } else { f32::from(self.sides.bottom) };
        if self.end.visible_end == pen.start && top >= 0.0 && pen.y + pen.height + under <= area.height {
            self.end.visible_end = next;
        }
        if kind == Break::End && top >= area.height { return; }
        pen.height = settle_row(frame, ink.first, (area.y + pen.y, pen.height), ink.settle || ink.baseline.mixed, &ink.images,
                                (&self.metrics, chrome.face_base), (&mut self.cursor.rect, pen.y));
        let truncated = kind != Break::Wrap && pen.cut.is_some();
        let rtl = self.direction == Some(true);
        let (left, right) = if rtl { (truncated, pen.shift > 0.0) } else { (pen.shift > 0.0, truncated) };
        ink::clip_row(frame, ink.first, area, self.room, left, right);
        self.end.rows.push(Row { start: pen.start, y: top, height: pen.y - top + pen.height + under });
        let scrolled = pen.shift > 0.0 && (kind != Break::End || pen.start < chrome.snapshot.text.utf8.len());
        if kind == Break::Wrap {
            self.marks.push(RowMarks::wrapped(pen.continuation).directed(rtl));
        } else {
            self.marks.push(RowMarks::last(pen.continuation, scrolled, truncated).directed(rtl));
            if scrolled && self.ends.dollar > 0.0 && pen.y + self.metrics[0].1 > 0.0 {
                let x = if rtl { self.ends.inner - self.ends.dollar } else { pen.x0 };
                glyph(frame, self.left_glyph, area.x + x, area.y + pen.y, self.metrics[0], FaceId::new(chrome.face_base));
            }
        }
        ink.first = frame.rows.len();
        ink.settle = false;
        ink.baseline = Baseline::default();
        ink.images.clear();
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Break { Newline, Wrap, End }

/// A character and its glyph metrics before deciding whether it wraps.
struct Character<'s> {
    byte: usize,
    ch: char,
    index: usize,
    id: FaceId,
    shown: Shown,
    span: Option<&'s romacs_display_protocol::font::ShapedSpan>,
    stretch: Option<&'s Stretch>,
    ascent: f32,
    height: f32,
    step: BoxStep,
    opening: bool,
}

impl Character<'_> {
    fn baseline(&self) -> Option<f32> {
        (!matches!(self.shown, Shown::Image(_))).then_some(self.ascent)
    }
}

impl Walk<'_> {
    fn character<'s>(&mut self, frame: &FrameGlyphBuffer, byte: usize, ch: char, stretch: Option<&'s Stretch>,
                     image: Option<&InlineImage>) -> Character<'s> {
        let snapshot = self.chrome.snapshot;
        let handle = face_at(&snapshot.text, byte, 0);
        let id = FaceId::new(self.chrome.face_base + handle);
        let index = handle as usize;
        let (ascent, height, cell, _) = self.chrome.metrics[index];
        let shown = match image {
            Some(image) => Shown::Image(*image),
            None => shown_at(&snapshot.text, (byte, ch), stretch.map(|s| s.width.inside(self.sides)), &mut self.ink.inside, frame, id, cell),
        };
        let (ascent, height) = match &shown {
            Shown::Image(i) => (px::signed(i.ascent), px::signed(i.ascent + i.descent)),
            _ if escaped(&snapshot.text, byte, ch) => (ascent, height),
            _ => shown_rise(frame, id, (&snapshot.text.utf8, byte, ch), &shown, (ascent, height), &mut self.ink.cluster_rise),
        };
        let (ascent, height) = if own_height(&shown) { (ascent, height) } else { roomy(snapshot, (ascent, height)) };
        let opening = !self.ink.box_open;
        let step = if self.breaks.boxes {
            box_step(&snapshot.faces, &snapshot.text, (0, index), (byte, ch), shows_glyphs(&shown), self.ink.box_open, false)
        } else { BoxStep::NONE };
        self.ink.box_open = step.open;
        Character { byte, ch, index, id, shown, span: None, stretch, ascent, height, step, opening }
    }

    /// The position of a TAB counts from after the gutter at the start
    /// of the line, even on a continuation.
    fn width(&self, frame: &FrameGlyphBuffer, item: &Character<'_>) -> f32 {
        let pen = &self.pen;
        let limit = (self.mode != LineWrap::Truncate).then_some(self.ends.last_x);
        shown_advance(frame, &item.shown, item.id, self.metrics[item.index], self.chrome.snapshot.tab_width,
                      (pen.x, pen.x + pen.continued, pen.x0), limit) + item.step.lead + item.step.trail
    }

    fn place(&mut self, frame: &mut FrameGlyphBuilder<'_>, resolver: &mut FontResolver, item: &Character<'_>, starting: bool, at_point: bool) {
        let truncate = self.mode == LineWrap::Truncate;
        let ruled = item.stretch.is_some_and(|s| s.rule.is_some());
        let edge = (truncate && ruled).then_some(self.ends.last_x + self.pen.shift);
        let mut width = tree::rule_fit(self.width(frame, item), self.pen.x, edge);
        if self.pen.cut.is_some() { self.pen.x += width; return; }
        let chrome = self.chrome;
        let breaking = match self.mode {
            LineWrap::Word => self.breaks.at(item.byte, chrome, frame, self.ends.last_x, &self.prefixes),
            LineWrap::Window => self.pen.hpos > 0 && self.pen.x + width > self.ends.last_x && !matches!(item.shown, Shown::Inside),
            LineWrap::Truncate => false,
        };
        if breaking || starting {
            self.wrap(frame, item, breaking, starting);
            self.prefix(frame, item.byte, true);
            width = self.width(frame, item);
        }
        let pen = &mut self.pen;
        pen.height = pen.height.max(item.height);
        let (ascent, height, ..) = self.metrics[item.index];
        self.ink.baseline.meet(item.baseline(), (item.ascent, item.height) != (ascent, height));
        let visible = pen.drawing && chrome.area.height > 0.0 && pen.y < chrome.area.height
            && (pen.y + item.height > 0.0 || item.stretch.is_some_and(|s| s.tree.is_some())) && pen.x - pen.shift < self.ends.inner;
        if truncate && pen.x + width > self.ends.last_x + pen.shift && item.shown.truncates(Px(pen.x) == Px(pen.x0)) {
            if visible && chrome.snapshot.chrome.right_fringe == 0 {
                glyph(frame, self.special, chrome.area.x + pen.x - pen.shift, chrome.area.y + pen.y, self.metrics[0], FaceId::new(chrome.face_base));
            }
            pen.cut = Some(pen.x);
            if at_point { self.truncated_point(item.ascent); }
        } else {
            let x = pen.x;
            let panned = matches!(item.shown, Shown::Image(image) if image.image != 0) && x + width > pen.x0 + pen.shift;
            let sized = own_height(&item.shown) && Px(x) == Px(self.pen.x0 + self.pen.shift);
            self.paint(frame, resolver, item, width, visible && (panned || sized || self.in_from_left(x, width)), at_point);
            if !matches!(item.shown, Shown::Stretch(_)) || width > 0.0 { self.pen.hpos += 1; }
        }
        // Past the truncation the rest of the line still counts toward point's x.
        self.pen.x += width;
    }

    /// Starting in the middle of a row forces a break. A TAB that did
    /// not fit continues from the text area's edge.
    fn wrap(&mut self, frame: &mut FrameGlyphBuilder<'_>, item: &Character<'_>, breaking: bool, starting: bool) {
        let chrome = self.chrome;
        if breaking && self.pen.drawing {
            if chrome.snapshot.chrome.right_fringe == 0 && self.pen.y < chrome.area.height && self.pen.y + self.metrics[0].1 > 0.0 {
                glyph(frame, self.special, chrome.area.x + self.pen.x, chrome.area.y + self.pen.y, self.metrics[0], FaceId::new(chrome.face_base));
            }
            self.finish_row(frame, item.byte, Break::Wrap);
            self.pen.start = item.byte;
        }
        self.ink.baseline.begin_row();
        let pen = &mut self.pen;
        pen.continuation = true;
        pen.continued += (if breaking && matches!(item.shown, Shown::Tab) { self.ends.last_x } else { pen.x }) - f32::from(self.sides.left);
        let top = if starting { -px::of(chrome.snapshot.vscroll_px) } else { pen.y + pen.height };
        pen.reset(chrome.text_left(item.byte), top, self.metrics[0].1);
        pen.drawing |= starting;
        if breaking && pen.drawing && top >= chrome.area.height { self.end.end = item.byte; }
    }

    /// The top of the row, whose first has the line's room over it.
    fn top(&self) -> f32 { self.pen.y - if self.pen.continuation { 0.0 } else { f32::from(self.sides.top) } }

    /// Whether a line number or a box's edge stands before the text.
    fn guarded(&self) -> bool { self.chrome.snapshot.line_numbers.is_some() || self.sides.left > 0 }

    fn left_mark(&self) -> f32 {
        if self.pen.shift > 0.0 { self.ends.dollar } else { 0.0 }
    }

    /// Clipped glyphs may show their right half, but cannot overlap a
    /// line number or the left truncation glyph.
    fn in_from_left(&self, x: f32, advance: f32) -> bool {
        let left = self.pen.x0 + self.pen.shift;
        x + advance > left && (x >= left + self.left_mark() || (!self.guarded() && self.left_mark() == 0.0))
    }

    fn end_of_line(&mut self, empty: bool) {
        let pen = &self.pen;
        let place = pen.place(pen.x, self.sides.right, (pen.shift > 0.0 && !empty, true));
        let (ascent, _, cell, _) = self.metrics[0];
        self.cursor.own = false;
        self.cursor.rect = Some((place.x, pen.y, cell, pen.height, ascent, None, false));
        self.end.point = Some(place);
    }

    fn truncated_point(&mut self, ascent: f32) {
        let pen = &self.pen;
        let place = pen.place(pen.x, self.sides.right, (pen.shift > 0.0, false));
        let cell = CharCell { x: place.x, width: self.metrics[0].2, byte: None };
        self.cursor.own = false;
        // The row of a window that starts past the cut begins at its top.
        let y = if pen.drawing { pen.y } else { -px::of(self.chrome.snapshot.vscroll_px) };
        self.cursor.rect = Some((place.x, y, cell.width, pen.height, ascent, Some(cell), false));
        self.end.point = Some(place);
    }

    /// A visible position takes its own cell. A position scrolled out on
    /// the left shows on the truncation glyph or the first glyph in view.
    fn point(&mut self, item: &Character<'_>, width: f32, cursor: f32, byte: Option<u32>) {
        let pen = &self.pen;
        let inside = matches!(item.shown, Shown::Inside);
        let (x, cursor, byte) = if inside { self.cursor.composed } else { (pen.x, cursor, byte) };
        let place = pen.place(x, self.sides.right, (pen.shift > 0.0, false));
        let in_view = self.in_from_left(x, if inside { cursor } else { width });
        let mark = self.left_mark();
        let (_, height, cell, _) = self.metrics[0];
        self.cursor.own = own_height(&item.shown) && (in_view || mark == 0.0);
        self.cursor.rect = Some(if !in_view && mark > 0.0 {
            (pen.x0, pen.y, mark, height, AT_ROW_TOP, Some(CharCell { x: pen.x0, width: mark, byte: None }), false)
        } else {
            let at = if in_view {
                shows_glyphs(&item.shown).then_some(CharCell { x: x - pen.shift, width: cursor, byte })
            } else {
                self.cursor.first_in_view = Some(pen.start);
                None
            };
            let width = if Px(place.x) == Px(x - pen.shift) { cursor } else { cell };
            (place.x, pen.y, width, pen.height, item.ascent, at, false)
        });
        self.end.point = Some(place);
    }
}

impl Walk<'_> {
    /// Each glyph records the source byte relative to this row's start.
    fn paint(&mut self, frame: &mut FrameGlyphBuilder<'_>, resolver: &mut FontResolver, item: &Character<'_>, width: f32, visible: bool, at_point: bool) -> f32 {
        let pen = &self.pen;
        let byte = item.byte.checked_sub(pen.start).and_then(|at| u32::try_from(at).ok());
        let mark = frame.rows.len();
        let cursor = match &item.shown {
            Shown::Tab | Shown::Stretch(_) => {
                let tab = matches!(item.shown, Shown::Tab);
                // One with a height of its own makes its row as high, however narrow.
                if visible && (tab || own_height(&item.shown) || width > 0.0) {
                    self.ink.mark_stretch(mark, item);
                    self.stretch(frame, item, width);
                }
                // A stretch cursor is no wider than a column.
                let cell = self.metrics[0].2;
                if tab { width.min(cell) } else { width.clamp(0.0, cell) }
            }
            Shown::Image(image) => {
                if visible {
                    let cut = if self.guarded() { (pen.x0 + pen.shift - pen.x).max(0.0) } else { 0.0 };
                    // What is over the room right of the line.
                    let over = if self.sides.right > 0 { (pen.x - pen.shift + width - self.ends.inner).max(0.0) } else { 0.0 };
                    let slot = Rect::new(self.chrome.area.x - pen.shift + pen.x + cut, self.chrome.area.y + pen.y, width - cut - over, item.height);
                    paint_image(frame, &ink::crop_image(*image, (cut, over)), slot, &self.chrome.snapshot.faces[item.index], item.id);
                    // The slot and every component of the image move together.
                    self.ink.images.extend((mark..frame.rows.len()).map(|at| (at, item.ascent)));
                }
                width
            }
            Shown::Glyphs(glyphs) => self.glyphs(frame, item, *glyphs, visible),
            Shown::Composed { end, advance } => {
                if visible { self.composed(frame, resolver, item, *end, *advance); }
                self.cursor.composed = (pen.x, *advance + item.step.lead, byte);
                *advance + item.step.lead
            }
            Shown::Inside => 0.0,
        };
        frame.set_char_bytes(mark, byte);
        if visible && !matches!(item.shown, Shown::Inside) {
            self.ink.settle |= shows_glyphs(&item.shown) && item.step.top > 0.0;
            if self.cursor.first_in_view == Some(pen.start) {
                self.cursor.first_in_view = None;
                self.cursor.own = own_height(&item.shown);
                if let Some(rect) = self.cursor.rect.as_mut() {
                    let cell = CharCell { x: pen.x - pen.shift, width: cursor, byte };
                    (rect.4, rect.5) = (item.ascent, shows_glyphs(&item.shown).then_some(cell));
                }
            }
        }
        if at_point { self.point(item, width, cursor, byte); }
        cursor
    }

    fn stretch(&self, frame: &mut FrameGlyphBuilder<'_>, item: &Character<'_>, width: f32) {
        let x = self.chrome.area.x - self.pen.shift + self.pen.x;
        let y = self.chrome.area.y + self.pen.y;
        let fill = color(self.chrome.snapshot.faces[item.index].background);
        let look = StretchLook {
            edges: if item.step.boxed { edges(item.opening, item.step.ends) } else { Edges::Both },
            tree: item.stretch.and_then(|s| s.tree.as_ref()).map(|t| Box::new(tree::connector(t))),
            rule: item.stretch.and_then(|s| s.rule),
            ink: false,
        };
        frame.add_stretch((x, y, frame.slot_row(y)), (width, item.height), fill, item.id, look);
    }

    /// The left side of a box is a spacer. Its right side belongs to the
    /// last glyph, and the cursor covers the first glyph and its sides.
    fn glyphs(&self, frame: &mut FrameGlyphBuilder<'_>, item: &Character<'_>, glyphs: Glyphs, visible: bool) -> f32 {
        let area = self.chrome.area;
        let (ox, top) = (area.x - self.pen.shift, area.y + self.pen.y);
        if visible { self.leading_side(frame, item, ox + self.pen.x, top); }
        let step = &item.step;
        let cell = self.metrics[item.index].2;
        let (mut at, mut first) = (self.pen.x + step.lead, None);
        for (n, ch) in glyphs.chars().enumerate() {
            let last = n + 1 == glyphs.len;
            let width = advance(frame, item.id, ch, cell) + if last { step.trail } else { 0.0 };
            if visible && at - self.pen.shift < self.ends.inner {
                let sides = if step.boxed { edges(step.side == 0.0 && n == 0 && item.opening, last && step.ends) } else { Edges::Both };
                if let Some(shown) = self.chrome.glyphless.get(item.index, ch) {
                    let trail = if step.boxed { width - px::signed(i64::from(shown.width)) } else { 0.0 };
                    let at = self.chrome.glyphless.paint(frame, (item.index, item.id), shown, (ox + at, top),
                                                        (item.ascent, item.height), crate::glyphless::Cell::Text { trail });
                    if step.boxed { set_glyph_box_edges(frame, at, sides); }
                } else {
                    frame.add_char(ch, (ox + at, top, frame.slot_row(top)), (width, item.height, item.ascent), item.id, sides);
                }
            }
            first.get_or_insert(width);
            at += width;
        }
        first.unwrap_or(cell) + step.lead
    }

    fn leading_side(&self, frame: &mut FrameGlyphBuilder<'_>, item: &Character<'_>, x: f32, y: f32) {
        if item.step.lead > 0.0 {
            let background = color(self.chrome.snapshot.faces[item.index].background);
            frame.add_stretch((x, y, frame.slot_row(y)), (item.step.lead, item.height), background, item.id, StretchLook { edges: Edges::Left, ..StretchLook::default() });
        }
    }

    fn composed(&self, frame: &mut FrameGlyphBuilder<'_>, resolver: &mut FontResolver, item: &Character<'_>, end: usize, advance: f32) {
        if advance <= 0.0 && item.span.is_some_and(|s| s.glyphs.is_empty()) { return; }
        let x = self.chrome.area.x - self.pen.shift + self.pen.x;
        let y = self.chrome.area.y + self.pen.y;
        self.leading_side(frame, item, x, y);
        let step = &item.step;
        let sides = if step.boxed { edges(step.side == 0.0 && item.opening, step.ends) } else { Edges::Both };
        let at = (x + step.lead, y, frame.slot_row(y));
        let metrics = (advance + step.trail, item.height, item.ascent);
        if let Some(span) = item.span {
            frame.add_shaped(span.clone(), at, metrics, item.id, sides);
        } else {
            let cluster = &self.chrome.snapshot.text.utf8[item.byte..end];
            publish_selected_glyph(frame, resolver, item.id, cluster);
            frame.add_composed_char((cluster, item.ch), at, metrics, item.id, sides);
        }
    }
}

/// The slot in the face's background, then its image, native surface or
/// failed-image outline, and any relief around the slice.
fn paint_image(frame: &mut FrameGlyphBuilder<'_>, image: &InlineImage, slot: Rect, face: &Face, id: FaceId) {
    frame.add_stretch((slot.x, slot.y, frame.slot_row(slot.y)), (slot.width, slot.height), color(face.background), id, StretchLook::default());
    let (sx, sy, sw, sh) = image.source;
    let (left, top) = (slot.x + px::signed(image.body_x), slot.y + px::signed(image.body_y));
    let (width, height) = (px::signed(sw), px::signed(sh));
    if image.image != 0 {
        let full_width = px::signed(image.full.0.max(1));
        let full_height = px::signed(image.full.1.max(1));
        let source = ImageSourceRect::new(px::signed(sx) / full_width, px::signed(sy) / full_height, width / full_width, height / full_height)
            .unwrap_or(ImageSourceRect::FULL);
        frame.add_image((ImageId::new(image.image), source), (left, top, frame.slot_row(top)), (width, height), slot, id);
    } else if image.surface != 0 {
        frame.add_surface((SurfaceId::new(image.surface), image.presentation), (left, top, frame.slot_row(top)), (width, height), id);
    } else {
        let ink = color(face.foreground);
        for (x, y, w, h) in [(left, top, width, 1.0), (left, top + height - 1.0, width, 1.0),
                             (left, top, 1.0, height), (left + width - 1.0, top, 1.0, height)] {
            frame.add_stretch((x, y, frame.slot_row(y)), (w, h), ink, id, StretchLook::ink());
        }
    }
    let base = image.relief_background.unwrap_or_else(|| {
        let [red, green, blue] = face.background;
        u32::from_be_bytes([0, red, green, blue])
    });
    for (x, y, w, h, pixel) in relief_strips(image, slot.x, slot.y, base) {
        frame.add_stretch((x, y, frame.slot_row(y)), (w, h), Color::from_pixel(pixel), id, StretchLook::ink());
    }
}
