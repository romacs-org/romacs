//! Frame-at-once check for prefixes. Read the original snapshot's runs
//! directly and use the frame's advances, independent of the line cache.
use super::{BoxStep, Character, Chrome, FaceId, FrameGlyphBuffer, FrameGlyphBuilder, Shown, Walk, roomy, shown_advance};
use crate::whole::font_rise;
use romacs_layout_input::{Prefix, StretchWidth};
use crate::{line::PrefixScript, shaping::ShapedCell};
use super::{Edges, Prefixes};

pub(super) fn items<'a>(scripts: &'a Prefixes, chrome: &Chrome<'_>, frame: &FrameGlyphBuffer, at: usize, wrap: bool,
                                 last: f32, rtl: bool) -> Vec<(Character<'a>, f32)> {
    let runs = &chrome.snapshot.prefixes;
    let first = runs.partition_point(|r| r.bytes.end <= at);
    let Some(run) = runs.get(first).filter(|r| r.bytes.contains(&at)) else { return vec![] };
    let mut result = vec![];
    let x0 = chrome.text_left(at);
    let mut x = x0;
    let limit = last - chrome.metrics[0].2;
    let bound = (chrome.snapshot.hscroll.is_zero() && chrome.snapshot.wrap != romacs_layout_input::LineWrap::Truncate).then_some(last);
    let mut append = |ch, handle: u32, shown, shape: Option<&'a ShapedCell>| {
        let index = handle as usize;
        let id = FaceId::new(chrome.face_base + handle);
        let metrics = chrome.metrics[index];
        let width = shape.map_or_else(|| shown_advance(frame, &shown, id, metrics, chrome.snapshot.tab_width, (x, x, x0), bound), |s| s.width);
        let width = if matches!(shown, Shown::Stretch(_)) { width.min(limit - x).max(0.0) } else { width };
        x += width;
        if x > limit { return false; }
        let face = (metrics.0, metrics.1);
        let (ascent, height) = match (&shown, shape) {
            (Shown::Stretch(space @ StretchWidth::Sized { .. }), _) => space.rise(face),
            (Shown::Stretch(_), _) => roomy(chrome.snapshot, face),
            (_, Some(s)) => roomy(chrome.snapshot, s.rise),
            _ => roomy(chrome.snapshot, font_rise(frame, id, ch, face)),
        };
        result.push((Character { byte: at, ch, index, id, shown, span: shape.map(|s| &s.span), stretch: None, ascent, height,
                                step: BoxStep::NONE, opening: false }, width));
        true
    };
    match if wrap { run.wrap.as_deref() } else { run.line.as_deref() } {
        Some(Prefix::Text(chars)) => PrefixScript::cells(scripts[first][usize::from(wrap)].as_deref(), chars, rtl,
            |(ch, face), shape| append(ch, face.0, crate::shown(ch, false), shape)),
        Some(Prefix::Space(width)) => { append(' ', 0, Shown::Stretch(width.inside(chrome.rooms.at(at))), None); }
        None => {}
    }
    result
}

impl Walk<'_> {
    pub(super) fn prefix(&mut self, frame: &mut FrameGlyphBuilder<'_>, at: usize, wrap: bool) {
        if self.chrome.snapshot.prefixes.is_empty() { return; }
        let cells = items(&self.prefixes, self.chrome, frame, at, wrap, self.ends.last_x + self.pen.shift, self.direction == Some(true));
        for (item, width) in cells {
            let (a, h, ..) = self.metrics[item.index];
            self.ink.baseline.meet(Some(item.ascent), (a, h) != (item.ascent, item.height));
            self.pen.height = self.pen.height.max(item.height);
            let x = self.pen.x;
            let visible = if self.direction == Some(true) {
                let screen = self.screen(self.ends.inner - (x - self.pen.x0) - width);
                self.pen.x = screen + self.pen.shift;
                self.in_view(screen, width)
            } else { self.in_from_left(x, width) };
            if self.pen.drawing && self.pen.y < self.chrome.area.height && self.pen.y + item.height > 0.0
                && visible {
                if let Some(span) = item.span {
                    if width > 0.0 || !span.glyphs.is_empty() {
                        let top = self.chrome.area.y + self.pen.y;
                        let pos = (self.chrome.area.x + self.pen.x - self.pen.shift, top, frame.slot_row(top));
                        frame.add_shaped(span.clone(), pos, (width, item.height, item.ascent), item.id, Edges::Both);
                    }
                } else if let Shown::Glyphs(glyphs) = item.shown {
                    self.glyphs(frame, &item, glyphs, true);
                } else if width > 0.0 {
                    self.ink.mark_stretch(frame.rows.len(), &item);
                    self.stretch(frame, &item, width);
                }
            }
            self.pen.x = x + width;
        }
    }
}
