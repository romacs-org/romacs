//! Adjacent block-cursor positions on the same rows as painting. Soft
//! wraps preserve the line's reading direction. A hard break can change it.
use super::{Kept, LineHandle, LineKind, Pass, Reply, line_start};
use std::ops::Range;
use unicode_segmentation::GraphemeCursor;

impl Pass<'_, '_> {
    pub(super) fn row_end(&mut self, kept: &mut Kept, from: usize, anchor: usize, exclusive: bool) -> Result<usize, String> {
        if self.ctx.width == 0 { return Ok(from); }
        let head = line_start(self.view, from);
        let start = if head < anchor && anchor <= from { anchor } else { head };
        let zv = self.view.bounds().end;
        let mut line = self.read_line(kept, start, zv, false, None)?;
        let index = line.row_holding(from - line.start, kept)?;
        let Some(row) = line.row(index, kept)? else { return Ok(from) };
        if !row.continued {
            return Ok(line.next_line_start(self.view, zv).map_or(zv, |next| next - 1));
        }
        let at = if exclusive {
            row.end
        } else if let Some(stops) = row.stops {
            stops.last_logical().unwrap_or(row.restart.at)
        } else if matches!(line.kind, LineKind::Cells(_)) {
            row.end.saturating_sub(1)
        } else {
            let (sample, _) = line.sample(0, kept);
            grapheme_step(&sample.text, Some(row.end), false, &(0..0))?.unwrap_or(row.restart.at)
        };
        Ok(line.start + at)
    }

    pub(super) fn visual(&mut self, kept: &mut Kept, pos: usize, right: bool, anchor: Option<(usize, usize)>) -> Result<Reply, String> {
        let bounds = self.view.bounds();
        let (lo, hi) = anchor.unwrap_or_default();
        let mut start = line_start(self.view, pos);
        let mut line = self.read_line(kept, start, bounds.end, true, Some(pos.max(hi)))?;
        let forward = right != line.sample(0, kept).0.rtl();
        let mut from = Some(pos - start);
        loop {
            let skip = lo.saturating_sub(start)..hi.saturating_sub(start);
            if line.sample(0, kept).0.levels.is_some() && let Some(cut) = self.forced_start(&mut line, kept)? {
                // A forced row splits this line into two walks. The measured
                // prefix keeps the paragraph context but its end isn't a stop.
                let before = from.map_or(forward, |at| at < cut);
                for prefix in [before, !before] {
                    if prefix {
                        let mut head = self.read_line(kept, start, start + cut, true, None)?;
                        if let Some(at) = head.visual_target(kept, from, forward, &skip)? && at < cut {
                            return Ok(Reply::Visual(start + at));
                        }
                    } else {
                        line.restart_at(cut, kept)?;
                        if let Some(at) = line.visual_target(kept, from, forward, &skip)? {
                            return Ok(Reply::Visual(start + at));
                        }
                    }
                    if forward != prefix { break; }
                    from = (!forward).then_some(cut);
                }
            } else if let Some(at) = line.visual_target(kept, from, forward, &skip)? {
                return Ok(Reply::Visual(start + at));
            }
            if forward {
                let Some(next) = line.next_line_start(self.view, bounds.end) else { break };
                start = next;
            } else {
                if start <= bounds.start { break; }
                // The preceding hard line's reading end is its newline.
                if !(lo..hi).contains(&(start - 1)) { return Ok(Reply::Visual(start - 1)); }
                start = line_start(self.view, start - 1);
            }
            line = self.read_line(kept, start, bounds.end, false, Some(hi))?;
            from = None;
        }
        Ok(Reply::VisualBoundary { end: forward })
    }
}

impl LineHandle {
    /// FROM is a line-local byte, or None to enter at the reading edge.
    fn visual_target(&mut self, kept: &mut Kept, from: Option<usize>, forward: bool, skip: &Range<usize>) -> Result<Option<usize>, String> {
        // Counted ASCII lines only store a two-row sample.
        if matches!(self.kind, LineKind::Cells(_)) {
            return Ok(ascii_step(self.end - self.start, from, forward, skip));
        }
        let (line, _) = self.sample(0, kept);
        if line.levels.is_none() {
            return grapheme_step(&line.text, from, forward, skip);
        }
        let right = forward != line.rtl();
        let mut index = self.row_holding(from.unwrap_or(if forward { 0 } else { line.len() }), kept)?;
        let mut point = from;
        while let Some(row) = self.row(index, kept)? {
            let stops = row.stops.as_ref().ok_or("missing visual stops for fitted row")?;
            if let Some(at) = stops.adjacent(point.take(), right, forward, skip) {
                return Ok(Some(at));
            }
            if forward {
                if !row.continued { break; }
                index += 1;
            } else if index > 0 {
                index -= 1;
            } else {
                break;
            }
        }
        Ok(None)
    }
}

fn ascii_step(len: usize, from: Option<usize>, forward: bool, skip: &Range<usize>) -> Option<usize> {
    let at = match (from, forward) {
        (None, true) => 0,
        (None, false) => len,
        (Some(byte), true) => byte + 1,
        (Some(byte), false) => byte.checked_sub(1)?,
    };
    if !skip.contains(&at) { return (at <= len).then_some(at); }
    if forward { (skip.end <= len).then_some(skip.end) } else { skip.start.checked_sub(1) }
}

/// Ordinary LTR rows keep logical order even across a soft wrap. A cursor
/// can inspect the complete context without enumerating the line's cells.
fn grapheme_step(text: &str, from: Option<usize>, forward: bool, skip: &Range<usize>) -> Result<Option<usize>, String> {
    let at = from.unwrap_or(if forward { 0 } else { text.len() });
    if from.is_none() && !skip.contains(&at) { return Ok(Some(at)); }
    if !text.is_char_boundary(at) { return Err("invalid visual point byte".into()); }
    let mut cursor = GraphemeCursor::new(at, text.len(), true);
    loop {
        romacs_layout_input::cancel::check()?;
        let next = if forward { cursor.next_boundary(text, 0) } else { cursor.prev_boundary(text, 0) };
        let Some(byte) = next.map_err(|_| "incomplete visual line")? else { return Ok(None) };
        if !skip.contains(&byte) { return Ok(Some(byte)); }
    }
}
