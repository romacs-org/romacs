//! A prefix advances the pen before the first editable character. It
//! cannot itself cause a continuation, even on a very narrow window.
use super::{BoxStep, Character, Shown, Walk, shown};
use crate::line::Decoration;

impl Walk<'_> {
    /// Word lookahead and painting must leave the pen at the same x.
    pub(super) fn prefix(&mut self, at: usize, continuation: bool, x0: f32,
                         mut emit: impl FnMut(&mut Self, &Character, f32, f32)) -> f32 {
        let line = self.line;
        let runs = &line.prefixes;
        let i = runs.partition_point(|p| p.range.end <= at);
        let Some(run) = runs.get(i).filter(|p| p.range.contains(&at)) else { return x0 };
        let prefix = if continuation { &run.wrap } else { &run.line };
        let mut x = x0;
        // Leave one column for text so every row can make progress.
        let limit = self.context.last_x + self.context.shift - self.line.faces[0].metrics.2;
        let mut put = |ch, slot, glyph| {
            let (a, h, cell, space) = self.metrics(slot);
            let width = self.shown_advance(&glyph, slot, space, (x, x, x0));
            if x + width > limit { return false; }
            let (ascent, height) = self.rise(usize::MAX, ch, slot, &glyph, (a, h), (a, h));
            let item = Character { byte: usize::MAX, ch, slot, shown: glyph, ascent, height, cell, space,
                step: BoxStep::NONE, opening: false, mixed: (a, h) != (ascent, height) };
            let left = if self.line.rtl() { self.context.width - (x - x0) - width } else { x };
            emit(self, &item, left, width);
            x += width;
            true
        };
        match prefix {
            Some(Decoration::Text(chars)) => for &(ch, slot) in chars {
                if !put(ch, slot, shown(ch, false)) { break; }
            },
            Some(Decoration::Space(width)) => { put(' ', 0, Shown::Stretch(*width)); }
            None => {}
        }
        x
    }
}
