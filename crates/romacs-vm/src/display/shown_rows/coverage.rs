//! A lower bound on the height of the text already converted. Only
//! a newline delivered as itself is a safe place to stop the iterator.
use super::{Highlight, Question, Result, Value, Vm, Walk};
use romacs_layout_input::{InlineImage, LineWrap};
use std::ops::Range;

/// Only the display iterator can deliver image slots. An explicit
/// range requests all elements, a screen can stop at a row boundary.
#[derive(Clone, Copy)]
pub(super) enum Input {
    Characters,
    Elements(Option<u32>),
}

impl Input {
    pub(super) fn complete(self) -> Self {
        match self {
            Self::Characters => self,
            Self::Elements(_) => Self::Elements(None),
        }
    }
}

/// The pixels to cover, counted from the window start or a query's
/// anchor (which may be past the beginning of the converted text).
#[derive(Clone, Copy)]
pub(in crate::display) struct Screen {
    pub anchor: usize,
    pub pixels: u32,
    pub floor: u32,
    pub width: u32,
}

struct Coverage {
    screen: Screen,
    truncate: bool,
}

/// On a wrapped line of images and ordinary spaces, every image
/// after the first must fit. Even giving images the entire window
/// width, without gutters, spacing or prefixes, bounds their count
/// per row. Keep the arithmetic within exact integer pixels of f32.
fn image_height(images: &[InlineImage], width: u32, packed: bool) -> u32 {
    let mut smallest = u32::MAX;
    let mut tallest = 0;
    let mut narrowest = u32::MAX;
    for image in images {
        let height = u32::try_from(image.ascent.saturating_add(image.descent)).unwrap_or(0);
        smallest = smallest.min(height);
        tallest = tallest.max(height);
        narrowest = narrowest.min(u32::try_from(image.width).unwrap_or(0));
    }
    if !packed || width > 1 << 22 || narrowest == 0 { return tallest; }
    let per_row = (width / narrowest).max(1) as usize;
    let rows = u32::try_from(images.len().div_ceil(per_row)).unwrap_or(u32::MAX);
    tallest.max(rows.saturating_mul(smallest))
}

impl Coverage {
    /// An image contributes its final slot height (`Walk::rise` in
    /// romacs-layout), even if later baseline alignment grows the row.
    /// A truncated tail is never visited. Only the leading item is
    /// guaranteed to reach the pen in that case.
    fn height(&self, walk: &Walk, line: Range<usize>) -> u32 {
        let images = &walk.images[walk.images.partition_point(|i| i.byte < line.start)..];
        let end = if self.truncate { line.end.min(line.start + 1) } else { line.end };
        if images.first().is_none_or(|i| i.byte >= end) { return self.screen.floor; }
        let images = &images[..images.partition_point(|i| i.byte < end)];
        let i = walk.stretches.partition_point(|s| s.byte < line.start);
        let packed = images.len() > 1 && walk.stretches.get(i).is_none_or(|s| s.byte >= line.end)
            && walk.text.utf8.as_bytes()[line].iter().all(|&b| b == b' ');
        self.screen.floor.max(image_height(images, self.screen.width, packed))
    }

    /// The end of the first complete source line that covers the
    /// screen. Hidden or replaced breaks earn nothing. For a clipped
    /// first line the row containing the start earns only the floor:
    /// even a leading image may be above the cut.
    fn through(&mut self, walk: &Walk, limit: usize) -> Option<usize> {
        let anchor = self.screen.anchor;
        if anchor >= walk.to { return None; }
        let first = walk.rows.partition_point(|&(_, at)| at <= anchor);
        let mut from = walk.starts_row(anchor).then(|| walk.display_of(anchor));
        for &(end, at) in &walk.rows[first..] {
            if at > limit { break; }
            let height = match from {
                Some(start) => self.height(walk, start..end - 1),
                None => self.screen.floor,
            };
            self.screen.pixels = self.screen.pixels.saturating_sub(height);
            self.screen.anchor = at;
            if self.screen.pixels == 0 { return Some(at); }
            from = Some(end);
        }
        None
    }
}

impl Vm {
    /// Bound binary lines by their measured coverage. For images, check
    /// retained rows before requesting another line.
    pub(super) fn convert_screen(&mut self, window: Value, question: &mut Question,
        highlight: &Highlight, kept: Option<Walk>) -> Result<Option<Walk>> {
        // Layout accumulates y in f32. Above the exact integer range
        // an addition can round down by whole pixels.
        let screen = question.screen.filter(|s| self.ui.has_layout() && (1..=1 << 24).contains(&s.pixels));
        let mut kept = kept;
        if let Some(screen) = screen
            && let Some(walk) = self.octet_screen(window, question, screen, highlight, &mut kept)?
        {
            return Ok(Some(walk));
        }
        let (start, limit) = (question.shown.start, question.shown.end);
        let mut to = limit;
        if let (Some(s), Some(w)) = (screen, &kept)
            && !w.images.is_empty() && w.starts_row(start) && w.to > s.anchor.max(start) {
            to = w.to.min(limit);
        }
        let input = Input::Elements(screen.map(|s| s.pixels));
        let Some(mut walk) = self.walk_over(window, start..to, input, highlight, kept)? else { return Ok(None) };
        let Some(screen) = screen.filter(|_| !walk.images.is_empty()) else { return Ok(Some(walk)) };
        let buffer = self.window(window)?.buffer;
        let truncate = self.window_line_wrap(window, buffer)? == LineWrap::Truncate;
        let mut coverage = Coverage { screen, truncate };
        loop {
            if let Some(at) = coverage.through(&walk, limit) {
                question.at_zv &= at == limit;
                question.shown.end = at;
                question.screen = None;
                return Ok(Some(walk));
            }
            if walk.to >= limit { return Ok(Some(walk)); }
            self.native_poll_text()?;
            let input = Input::Elements(Some(coverage.screen.pixels));
            let Some(next) = self.walk_over(window, start..limit, input, highlight, Some(walk))? else { return Ok(None) };
            walk = next;
        }
    }
}
