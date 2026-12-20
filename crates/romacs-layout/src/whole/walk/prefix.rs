//! Frame-at-once check for prefixes. Read the original snapshot's runs
//! directly and use the frame's advances, independent of the line cache.
use super::{BoxStep, Character, Chrome, FaceId, FrameGlyphBuffer, FrameGlyphBuilder, Shown, Walk, shown_advance};
use crate::whole::font_rise;
use romacs_layout_input::Prefix;

pub(super) fn items(chrome: &Chrome<'_>, frame: &FrameGlyphBuffer, at: usize, wrap: bool,
                                 last: f32) -> Vec<(Character<'static>, f32)> {
    let runs = &chrome.snapshot.prefixes;
    let first = runs.partition_point(|r| r.bytes.end <= at);
    let Some(run) = runs.get(first).filter(|r| r.bytes.contains(&at)) else { return vec![] };
    let mut result = vec![];
    let x0 = chrome.gutter(at).0;
    let mut x = x0;
    let mut append = |ch, handle: u32, shown| {
        let index = handle as usize;
        let id = FaceId::new(chrome.face_base + handle);
        let metrics = chrome.metrics[index];
        let width = shown_advance(frame, &shown, id, metrics, chrome.snapshot.tab_width, (x, x, x0), Some(last));
        x += width;
        if x > last - chrome.metrics[0].2 { return false; }
        let (ascent, height) = font_rise(frame, id, ch, (metrics.0, metrics.1));
        result.push((Character { byte: at, ch, index, id, shown, span: None, stretch: None, ascent, height,
                                step: BoxStep::NONE, opening: false }, width));
        true
    };
    match if wrap { run.wrap.as_deref() } else { run.line.as_deref() } {
        Some(Prefix::Text(chars)) => for &(ch, face) in chars {
            if !append(ch, face.0, crate::shown(ch, false)) { break; }
        },
        Some(Prefix::Space(width)) => { append(' ', 0, Shown::Stretch(*width)); }
        None => {}
    }
    result
}

impl Walk<'_> {
    pub(super) fn prefix(&mut self, frame: &mut FrameGlyphBuilder<'_>, at: usize, wrap: bool) {
        if self.chrome.snapshot.prefixes.is_empty() { return; }
        for (item, width) in items(self.chrome, frame, at, wrap, self.last_x + self.pen.shift) {
            let (a, h, ..) = self.chrome.metrics[item.index];
            self.ink.settle |= (a, h) != (item.ascent, item.height);
            self.pen.height = self.pen.height.max(item.height);
            let x = self.pen.x;
            if self.direction == Some(true) { self.pen.x = self.chrome.area.width - (x - self.pen.x0) - width; }
            if self.pen.drawing && self.pen.y < self.chrome.area.height && self.pen.y + item.height > 0.0
                && self.in_from_left(self.pen.x, width) {
                if let Shown::Glyphs(glyphs) = item.shown {
                    self.glyphs(frame, &item, glyphs, true);
                } else if width > 0.0 { self.stretch(frame, &item, width); }
            }
            self.pen.x = x + width;
        }
    }
}
