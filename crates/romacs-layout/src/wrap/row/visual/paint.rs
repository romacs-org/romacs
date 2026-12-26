//! Draw the fitted row in physical order without changing its logical pen.
use super::{Ask, Character, Context, Progress, Restart, Shown, Visual, Walk};
use crate::wrap::{Edges, Fill, Ink, Op, Pointed, row::below};
use crate::{edges, shows_glyphs};
use romacs_display_protocol::CharCell;
use romacs_layout_input::PointPlace;

impl Walk<'_> {
    pub(super) fn paint_visual(&mut self, visual: &Visual, row: &mut Progress, ask: &mut Ask, continued: bool) -> Result<crate::wrap::Coverage, String> {
        let line = self.line;
        let nominal = line.faces[0].metrics.2;
        let mut coverage = crate::wrap::Coverage::default();
        for (i, (x, cell, end, cell_rtl)) in visual.placed().enumerate() {
            crate::poll(i)?;
            let at_point = ask.point.is_some_and(|p| (cell.at..end).contains(&p));
            let visible = visual.in_view(self.context, row, x, cell.width);
            if visible && cell.width > 0.0 {
                coverage.show(cell.at - row.restart.at, end - row.restart.at);
            }
            if !visible && !at_point { continue; }
            let state = Restart { at: cell.at, box_open: cell.open, ..row.restart };
            let Some(ch) = line.text[cell.at..].chars().next() else { continue };
            let mut item = self.visual_item(&state, ch);
            if item.step.boxed && cell_rtl {
                std::mem::swap(&mut item.step.lead, &mut item.step.trail);
                std::mem::swap(&mut item.opening, &mut item.step.ends);
            }
            row.min_height = row.min_height.min(item.height);
            let visible = visible && below(ask.clip, item.height);
            row.settle |= visible && (matches!(item.shown, Shown::Image(_)) || item.step.top > 0.0);
            let byte = cell.at.checked_sub(row.restart.at).and_then(|b| u32::try_from(b).ok());
            let ops = ask.ops.as_deref_mut().filter(|_| visible);
            let cursor = if let Some(shaped) = line.shaped.get().and_then(|s| s.cell(cell.at)) {
                if let Some(ops) = ops { draw_shaped(ops, shaped, &item, x, byte); }
                shaped.width + item.step.lead
            } else {
                let cut = if self.context.guarded() { (row.pen.x0 + visual.shift - x).max(0.0) } else { 0.0 };
                let over = self.context.over(x + cell.width - visual.shift);
                self.draw(&item, (x, (cut, over)), cell.width, byte, ops, &mut row.images)
            };
            if at_point {
                let glyph = shows_glyphs(&item.shown).then_some(CharCell { x: x - visual.shift, width: cursor, byte });
                let mut point = visual.point(row, self.context, x, (cursor, item.ascent, nominal), glyph, false);
                point.rtl = cell_rtl;
                point.room = self.context.spacing(&item.shown);
                row.point = Some(point);
            }
        }
        self.finish_visual(visual, row, ask, continued);
        Ok(coverage)
    }

    fn finish_visual(&mut self, visual: &Visual, row: &mut Progress, ask: &mut Ask, continued: bool) {
        let line = self.line;
        let (ascent, default, nominal, _) = self.default_metrics();
        if !continued && ask.point == Some(visual.end) {
            let x = if visual.rtl { visual.left - nominal } else { visual.right };
            row.point = Some(visual.point(row, self.context, x, (nominal, ascent, nominal), None, true));
        }
        if continued || row.pen.cut.is_some() {
            if below(ask.clip, default) {
                let x = visual.mark_x(self.context, row, continued);
                self.mark(x, ask.ops.as_deref_mut());
            }
        } else if let Some(slot) = line.extend && below(ask.clip, row.pen.row_height)
            && let Some(ops) = ask.ops.as_deref_mut()
        {
            visual.extend(self.context, row, slot, ops);
        }
    }
}

pub(in crate::wrap::row) fn draw_shaped(ops: &mut Vec<Op>, shaped: &crate::shaping::ShapedCell, item: &Character, x: f32, byte: Option<u32>) {
    if shaped.width <= 0.0 && shaped.span.glyphs.is_empty() { return; }
    let (slot, height, lead) = (item.slot, item.height, item.step.lead);
    if lead > 0.0 {
        ops.push(Op::solid((x, 0.0, lead, height), Fill::Background(slot), Ink::Face(slot), Edges::Left));
    }
    let edges = if item.step.boxed { edges(item.step.side == 0.0 && item.opening, item.step.ends) } else { Edges::Both };
    ops.push(Op::Shaped { span: shaped.span.clone(), x: x + lead, dy: 0.0, width: shaped.width + item.step.trail,
                          height, ascent: item.ascent, slot, edges, byte });
}

impl Visual {
    fn in_view(&self, context: &Context, row: &Progress, x: f32, width: f32) -> bool {
        let mark = if row.pen.cut.is_some() { context.width - context.last_x } else { 0.0 };
        let (left, right) = if self.rtl { (mark, context.left_mark()) } else { (context.left_mark(), mark) };
        let x = x - self.shift;
        let end = x + width;
        end > row.pen.x0 && x < context.width
            && (x >= row.pen.x0 + left || (left <= 0.0 && !context.guarded()))
            && (right <= 0.0 || end <= context.width - right)
    }

    fn point(&self, row: &Progress, context: &Context, x: f32, (cursor, ascent, nominal): (f32, f32, f32),
             cell: Option<CharCell>, at_eol: bool) -> Pointed {
        let pen = &row.pen;
        let in_view = self.in_view(context, row, x, cursor);
        let width = if in_view { cursor } else { nominal };
        let screen = x - self.shift;
        let cut = pen.cut.is_some();
        // An untruncated newline owns the space beyond the text. If
        // there is none, put it in the fringe, clear of the line number.
        let (at, width) = if at_eol && !cut && self.rtl && screen < pen.x0 {
            let room = screen + nominal - pen.x0;
            if room > 0.0 { (pen.x0, room) } else { (-nominal, nominal) }
        } else if at_eol && !cut && !self.rtl && screen >= context.width {
            (context.width, nominal)
        } else if in_view {
            (screen.max(pen.x0), width)
        } else {
            (screen.min(context.width - nominal).max(pen.x0), width)
        };
        let scrolled = context.shift > 0.0;
        let place = PointPlace {
            x: at, line_x: x + pen.state.continued, gutter: pen.x0, at_eol,
            truncated_left: if self.rtl { cut } else { scrolled },
            truncated_right: if self.rtl { scrolled } else { cut },
            coverage: romacs_layout_input::RowCoverage::Spans, rtl_width: self.rtl.then_some(width), right: context.room.sides.right.into(),
        };
        Pointed { rtl: self.rtl, rect: (at, width, pen.row_height, ascent), cell: cell.filter(|_| in_view), place, room: context.room.spacing }
    }

    fn mark_x(&self, context: &Context, row: &Progress, continued: bool) -> f32 {
        match (self.rtl, continued) {
            (true, true) => self.left - (context.width - context.last_x),
            (false, true) => self.right,
            (true, false) => row.pen.x0 + self.shift,
            (false, false) => context.last_x + self.shift,
        }
    }

    fn extend(&self, context: &Context, row: &Progress, slot: u16, ops: &mut Vec<Op>) {
        let left = row.pen.x0 + self.shift;
        let right = context.width + self.shift;
        let (from, to) = if self.rtl { (left, self.left.min(right)) } else { (self.right.max(left), right) };
        if from < to {
            let rect = (from, 0.0, to - from, row.pen.row_height);
            ops.push(Op::solid(rect, Fill::Background(slot), Ink::Face(slot), Edges::Both));
        }
    }
}
