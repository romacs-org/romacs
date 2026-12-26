//! Independently fit logical rows, then replay each in physical order.
//! Only widths and restart state are kept, even for a long truncated line.
use super::{Break, Character, Walk};
use crate::whole::{box_through, script::Script};
use crate::{BoxStep, Shown, face_at, glyph, px, shows_glyphs, tree};
use romacs_display_protocol::{CharCell, FaceId, FrameGlyphBuffer, FrameGlyphBuilder};
use romacs_font::FontResolver;
use romacs_layout_input::{LineWrap, PointPlace};
use std::ops::Range;

struct Cell {
    byte: usize,
    end: usize,
    width: f32,
    height: f32,
    ascent: Option<f32>,
    mixed: bool,
    open: bool,
    first: bool,
}

impl<'a> Walk<'a> {
    /// Recompute the same element at fit and paint time. The shaper's
    /// offsets count from the hard line, all other offsets from the snapshot.
    fn element<'s>(&mut self, frame: &FrameGlyphBuffer, script: &'s Script, byte: usize, ch: char) -> Character<'s> where 'a: 's {
        let snapshot = self.chrome.snapshot;
        let Some(cell) = script.shaped.cell(byte - script.start) else {
            let stretch = snapshot.stretches.binary_search_by_key(&byte, |s| s.byte).ok().map(|i| &snapshot.stretches[i]);
            let image = snapshot.images.binary_search_by_key(&byte, |i| i.byte).ok().map(|i| &snapshot.images[i]);
            // Every cell starts outside the preceding composed sequence.
            self.ink.inside = 0;
            return self.character(frame, byte, ch, stretch, image);
        };
        let handle = face_at(&snapshot.text, byte, 0);
        let index = handle as usize;
        let id = FaceId::new(self.chrome.face_base + handle);
        let end = script.start + cell.end;
        let opening = !self.ink.box_open;
        let step = if self.breaks.boxes {
            box_through(&snapshot.faces, &snapshot.text, index, end, true, self.ink.box_open)
        } else { BoxStep::NONE };
        self.ink.box_open = step.open;
        let (ascent, height) = super::roomy(snapshot, cell.rise);
        Character { byte, ch, index, id, shown: Shown::Composed { end, advance: cell.width }, span: Some(&cell.span),
                    stretch: None, ascent, height, step, opening }
    }

    fn fit(&mut self, frame: &FrameGlyphBuffer, script: &Script, range: Range<usize>) -> Result<Vec<Cell>, String> {
        let snapshot = self.chrome.snapshot;
        let text = &snapshot.text.utf8;
        let mut cells = Vec::new();
        let mut until = range.start;
        let mut group = 0;
        let origin = self.pen.x;
        let mut before = origin;
        for (i, (offset, ch)) in text[range.clone()].char_indices().enumerate() {
            crate::poll(i)?;
            let byte = range.start + offset;
            if cells.last().is_some_and(|c: &Cell| byte < c.end) { continue; }
            let first = byte >= until;
            if first {
                group = cells.len();
                before = self.pen.x;
                until = script.shaped.cell(byte - script.start).map_or(byte, |cell| script.start + cell.cluster_end);
            }
            let open = self.ink.box_open;
            let item = self.element(frame, script, byte, ch);
            let end = match item.shown { Shown::Composed { end, .. } => end, _ => byte + ch.len_utf8() };
            let rule = self.mode == LineWrap::Truncate && item.stretch.is_some_and(|s| s.rule.is_some());
            let width = tree::rule_fit(self.width(frame, &item), self.pen.x, rule.then_some(self.ends.last_x + self.pen.shift));
            let (ascent, height, ..) = self.metrics[item.index];
            let mixed = (item.ascent, item.height) != (ascent, height);
            cells.push(Cell { byte, end, width, height: item.height, ascent: item.baseline(), mixed, open, first });
            self.pen.x += width;
            if self.mode != LineWrap::Truncate && before > origin && self.pen.x > self.ends.last_x && self.pen.x > before {
                let split = if self.mode == LineWrap::Word { word_break(text, &snapshot.wrap_flips, &cells, group, end) } else { group };
                self.ink.box_open = cells[split].open;
                cells.truncate(split);
                self.pen.x = cells.iter().fold(origin, |x, cell| x + cell.width);
                break;
            }
        }
        for cell in &cells {
            self.pen.height = self.pen.height.max(cell.height);
            self.ink.baseline.meet(cell.ascent, cell.mixed);
        }
        Ok(cells)
    }
}

/// UAX #14 up to the overflowing cluster, with the displayed whitespace
/// classes of a replacement and a TAB taking precedence over the text.
fn word_break(text: &str, flips: &[usize], cells: &[Cell], overflow: usize, end: usize) -> usize {
    let start = cells[0].byte;
    let mut allowed = unicode_linebreak::linebreaks(&text[start..end]).map(|(at, _)| start + at).peekable();
    let flipped = |byte| flips.binary_search(&byte).is_ok();
    let space = |byte| text[byte..].starts_with([' ', '\t']) != flipped(byte);
    let mut last = None;
    for index in 1..=overflow {
        let (before, at) = (cells[index - 1].byte, cells[index].byte);
        if !cells[index].first { continue; }
        while allowed.next_if(|&b| b < at).is_some() {}
        let explicit = flipped(before) || flipped(at) || text[before..].starts_with('\t');
        let can_break = if explicit { space(before) && !space(at) } else { allowed.peek() == Some(&at) };
        if can_break { last = Some(index); }
    }
    last.unwrap_or(overflow)
}

impl Walk<'_> {
    fn continue_at(&mut self, byte: usize, drawing: bool) {
        let snapshot = self.chrome.snapshot;
        let tab = snapshot.text.utf8[byte..].starts_with('\t');
        self.ink.baseline.begin_row();
        let pen = &mut self.pen;
        if pen.x > pen.x0 { pen.continued += (if tab { self.ends.last_x } else { pen.x }) - f32::from(self.sides.left); }
        let top = if pen.drawing { pen.y + pen.height } else { -px::of(snapshot.vscroll_px) };
        pen.reset(self.chrome.text_left(byte), top, self.metrics[0].1);
        pen.continuation = true;
        pen.drawing = drawing;
        if drawing { pen.start = byte; }
    }

    pub(super) fn visual(&mut self, frame: &mut FrameGlyphBuilder<'_>, resolver: &mut FontResolver, text: &str, script: &Script) -> Result<bool, String> {
        let end = script.start + text.len();
        let mut from = script.start;
        let target = self.pen.start;
        while from < target {
            // A word can break before the window start because of a
            // character after it. Find that break before forcing the start.
            let (open, baseline) = (self.ink.box_open, self.ink.baseline);
            let limit = if self.mode == LineWrap::Word { end } else { target };
            let origin = self.pen.x;
            let prefix = self.fit(frame, script, from..limit)?;
            let next = prefix.last().map_or(target, |cell| cell.end);
            if next > target && limit > target {
                self.pen.x = origin;
                (self.ink.box_open, self.ink.baseline) = (open, baseline);
                self.fit(frame, script, from..target)?;
            }
            from = next.min(target);
            self.continue_at(from, from == target);
            self.prefix(frame, from, true);
        }
        loop {
            let origin = self.pen.x;
            let cells = self.fit(frame, script, from..end)?;
            let next = cells.last().map_or(end, |cell| cell.end);
            let below = self.top() >= self.chrome.area.height;
            if !below || self.chrome.snapshot.point_byte == from {
                self.replay(frame, resolver, script, text, (&cells, origin), from..next)?;
            }
            if below { return Ok(false); }
            self.end.end = next;
            if next == end { return Ok(true); }
            self.finish_row(frame, next, Break::Wrap);
            self.continue_at(next, true);
            self.prefix(frame, next, true);
            from = next;
        }
    }
}

impl Walk<'_> {
    /// Translate the unscrolled physical coordinate to the window.
    pub(super) fn screen(&self, x: f32) -> f32 {
        if self.direction == Some(true) { x + self.pen.shift } else { x - self.pen.shift }
    }

    pub(super) fn in_view(&self, screen: f32, width: f32) -> bool {
        let area = self.ends.inner;
        let cut = if self.pen.cut.is_some() { area - self.ends.last_x } else { 0.0 };
        let (left, right) = if self.direction == Some(true) { (cut, self.left_mark()) } else { (self.left_mark(), cut) };
        let gutter = self.pen.x0;
        if screen >= area || screen + width <= gutter { return false; }
        if (left > 0.0 || self.guarded()) && screen < gutter + left { return false; }
        right <= 0.0 || screen + width <= area - right
    }

    fn visual_point(&mut self, raw: f32, width: f32, ascent: f32, glyph: Option<CharCell>, at_eol: bool, cell_rtl: bool) {
        let pen = &self.pen;
        let screen = self.screen(raw);
        let visible = self.in_view(screen, width);
        let nominal = self.metrics[0].2;
        let rtl = self.direction == Some(true);
        let (scrolled, cut) = (pen.shift > 0.0, pen.cut.is_some());
        let mut width = if visible { width } else { nominal };
        let mut x = if visible { screen } else { screen.min(self.ends.inner - nominal) }.max(pen.x0);
        if at_eol && !cut {
            let edge = screen + width;
            if rtl && edge <= pen.x0 {
                x = -width;
            } else if rtl && screen < pen.x0 {
                width = edge - pen.x0;
            } else if !rtl && screen >= self.ends.inner {
                x = self.ends.inner;
            }
        }
        self.end.point = Some(PointPlace {
            x, line_x: raw + pen.continued, gutter: pen.x0, at_eol, coverage: romacs_layout_input::RowCoverage::Spans, rtl_width: rtl.then_some(width), right: self.sides.right.into(),
            truncated_left: if rtl { cut } else { scrolled },
            truncated_right: if rtl { scrolled } else { cut },
        });
        self.cursor.own = false;
        self.cursor.rect = Some((x, pen.y, width, pen.height, ascent, glyph.filter(|_| visible), cell_rtl));
    }

    fn replay(&mut self, frame: &mut FrameGlyphBuilder<'_>, resolver: &mut FontResolver, script: &Script, text: &str,
              (cells, origin): (&[Cell], f32), range: Range<usize>) -> Result<(), String> {
        let rtl = script.levels.rtl();
        let area = self.chrome.area;
        let (ascent, height, nominal, _) = self.metrics[0];
        let (advance, open) = (self.pen.x, self.ink.box_open);
        let left = if rtl { self.ends.inner - (advance - self.pen.x0) } else { origin };
        let continued = range.end < script.start + text.len();
        if self.mode == LineWrap::Truncate && advance > self.ends.last_x + self.pen.shift {
            self.pen.cut = Some(self.ends.last_x);
        }
        let starts: Vec<_> = cells.iter().map(|c| c.byte - script.start).collect();
        let relative = range.start - script.start..range.end - script.start;
        let mut coverage = crate::wrap::Coverage::default();
        let mut x = left;
        let order = script.levels.order(text, relative, &starts)?;
        for (n, i) in order.indices.into_iter().enumerate() {
            crate::poll(n)?;
            let cell = &cells[i];
            if cell.width > 0.0 && self.in_view(self.screen(x), cell.width) { coverage.show(cell.byte, cell.end); }
            self.draw_cell(frame, resolver, script, cell, x, order.levels[i].is_rtl());
            x += cell.width;
        }
        self.pen.x = advance;
        self.ink.box_open = open;
        if !continued && self.chrome.snapshot.point_byte == range.end {
            let raw = if rtl { left - nominal } else { advance };
            self.visual_point(raw, nominal, ascent, None, true, rtl);
        }
        if self.top() < area.height { self.end.visual_spans.extend(coverage.spans()); }
        if (continued || self.pen.cut.is_some()) && self.ends.last_x < self.ends.inner
            && self.pen.y < area.height && self.pen.y + height > 0.0 {
            let at = match (rtl, continued) {
                (true, true) => left - (self.ends.inner - self.ends.last_x),
                (true, false) => self.pen.x0,
                (false, true) => advance,
                (false, false) => self.ends.last_x,
            };
            glyph(frame, self.special, area.x + at, area.y + self.pen.y, self.metrics[0], FaceId::new(self.chrome.face_base));
        }
        Ok(())
    }

    fn draw_cell(&mut self, frame: &mut FrameGlyphBuilder<'_>, resolver: &mut FontResolver, script: &Script, cell: &Cell, raw: f32, cell_rtl: bool) {
        let snapshot = self.chrome.snapshot;
        let screen = self.screen(raw);
        let visible = self.in_view(screen, cell.width) && self.pen.y < self.chrome.area.height && self.pen.y + cell.height > 0.0;
        let point = (cell.byte..cell.end).contains(&snapshot.point_byte);
        if !visible && !point { return; }
        let Some(ch) = snapshot.text.utf8[cell.byte..].chars().next() else { return };
        self.ink.box_open = cell.open;
        let mut item = self.element(frame, script, cell.byte, ch);
        if item.step.boxed && cell_rtl {
            std::mem::swap(&mut item.step.lead, &mut item.step.trail);
            std::mem::swap(&mut item.opening, &mut item.step.ends);
        }
        self.ink.settle |= visible && item.step.top > 0.0;
        // The ordinary paint methods subtract the unsigned scroll distance.
        self.pen.x = screen + self.pen.shift;
        let cursor = self.paint(frame, resolver, &item, cell.width, visible, false);
        if point {
            let byte = cell.byte.checked_sub(self.pen.start).and_then(|b| u32::try_from(b).ok());
            let glyph = shows_glyphs(&item.shown).then_some(CharCell { x: screen, width: cursor, byte });
            self.visual_point(raw, cursor, item.ascent, glyph, false, cell_rtl);
            self.cursor.own = super::own_height(&item.shown);
        }
    }
}
