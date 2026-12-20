//! Shape one hard line before wrapping. Runs follow resolved fonts and
//! direction, so a change of foreground or selection never breaks joining.
//! The row walker places editable cells and clips shared glyphs to each cell.
use crate::bidi::{Levels, worker};
use crate::faces::{Faces, Fonts, Realized, bound_apart, rise_of};
use crate::line::LineText;
use crate::px;
use romacs_display_protocol::font::{ResolvedFont, ResolvedFontId, ResolvedGlyph, ShapedSpan};
use romacs_font::cluster::{is_composition_joiner, representative_char_for_cluster};
use romacs_font::itemize::{Script, cluster_script, coverage_keys, joined_script};
use romacs_font::shaping::{ShapedRun, Shaper};
use rustc_hash::FxHashMap;
use unicode_segmentation::UnicodeSegmentation;

#[cfg(test)]
mod tests;

/// Sparse in mixed lines. Ordinary ASCII and special display objects still
/// take the walker's own widths. Keys are logical line-relative byte offsets.
#[derive(Debug, Default)]
pub(crate) struct ShapedLine {
    cells: FxHashMap<usize, ShapedCell>,
    glyph_bytes: usize,
}

#[derive(Debug)]
pub(crate) struct ShapedCell {
    pub(crate) width: f32,
    pub(crate) span: ShapedSpan,
    pub(crate) rise: (f32, f32),
    /// Next editable position.
    pub(crate) end: usize,
    /// First break after a shared glyph, possibly beyond the next caret.
    pub(crate) cluster_end: usize,
}

#[derive(Clone, Copy)]
struct Unit {
    start: usize,
    end: usize,
    base: char,
    rise: (f32, f32),
}

struct Run {
    font: ResolvedFontId,
    script: Script,
    rtl: bool,
    units: Vec<Unit>,
}

impl Unit {
    fn new(start: usize, cluster: &str, rise: (f32, f32)) -> Option<Self> {
        Some(Self { start, end: start + cluster.len(), base: cluster.chars().next()?, rise })
    }

    fn special(self, line: &LineText) -> bool {
        self.base.is_control()
            // Animated braille needs individual cells. Keep combining sequences shaped.
            || (matches!(self.base, '\u{2800}'..='\u{28ff}') && self.end - self.start == self.base.len_utf8())
            || bound_apart(self.base)
            || line.is_raw(self.start)
            || line.image_at(self.start).is_some()
            || line.stretch_at(self.start).is_some()
    }
}

impl ShapedLine {
    pub(crate) fn new(
        line: &LineText,
        levels: &Levels,
        faces: &mut Faces,
        fonts: &mut Fonts<'_>,
    ) -> Result<Self, String> {
        let mut shaped = Self::default();
        let mut start = 0;
        for object in levels.object_ranges() {
            for range in [start..object.start, object.clone()] {
                if !range.is_empty() {
                    Piece::new(&line.text, range).append(&mut shaped, line, levels, faces, fonts)?;
                }
            }
            start = object.end;
        }
        if start < line.text.len() {
            Piece::new(&line.text, start..line.text.len()).append(&mut shaped, line, levels, faces, fonts)?;
        }
        romacs_layout_input::cancel::check()?;
        Ok(shaped)
    }

    pub(crate) fn cell(&self, byte: usize) -> Option<&ShapedCell> {
        self.cells.get(&byte)
    }

    pub(crate) fn bytes(&self) -> usize {
        self.glyph_bytes + self.cells.capacity() * (size_of::<(usize, ShapedCell)>() + 1)
    }

    fn empty(&mut self, unit: Unit, width: f32) {
        let span = ShapedSpan { base: unit.base, glyphs: std::sync::Arc::default() };
        self.cells
            .insert(unit.start, ShapedCell { width, span, rise: unit.rise, end: unit.end, cluster_end: unit.end });
    }
}

/// Grapheme boundaries and joining context stop at both edges of an
/// object. Unit offsets remain relative to the original hard line.
#[derive(Clone, Copy)]
struct Piece<'a> {
    text: &'a str,
    start: usize,
}

type Graphemes<'a> = Box<dyn Iterator<Item = (usize, &'a str)> + 'a>;

impl<'a> Piece<'a> {
    fn new(text: &'a str, range: std::ops::Range<usize>) -> Self {
        Self { start: range.start, text: &text[range] }
    }

    fn clusters(self) -> Result<Graphemes<'a>, String> {
        if self.text.len() < worker::LARGE {
            return Ok(Box::new(self.text.grapheme_indices(true)));
        }
        // Finding even the first boundary can scan millions of marks.
        let text = self.text.to_owned();
        let ranges = worker::run(move || {
            text.grapheme_indices(true).map(|(i, cluster)| i..i + cluster.len()).collect::<Vec<_>>()
        })?;
        Ok(Box::new(ranges.into_iter().map(move |r| (r.start, &self.text[r]))))
    }

    fn append(
        self,
        shaped: &mut ShapedLine,
        line: &LineText,
        levels: &Levels,
        faces: &mut Faces,
        fonts: &mut Fonts<'_>,
    ) -> Result<(), String> {
        let mut run: Option<Run> = None;
        for (i, (offset, cluster)) in self.clusters()?.enumerate() {
            let byte = self.start + offset;
            crate::poll(i)?;
            let rtl = levels.rtl_at(byte);
            if cluster.len() == 1 && !rtl {
                continue;
            }
            let face = &line.faces[usize::from(line.slot_at(byte))];
            let Some(mut unit) = Unit::new(byte, cluster, (face.metrics.0, face.metrics.1)) else { continue };
            if unit.special(line) {
                continue;
            }
            let info = Cluster::inspect(cluster, unit.base)?;
            if info.invisible {
                shaped.empty(unit, 0.0);
                continue;
            }
            if let Fonts::Cells { .. } = fonts {
                shaped.empty(unit, face.advance(info.probe, faces, fonts));
                continue;
            }
            let Some(id) = cluster_font(&info, face, faces, fonts)? else { continue };
            if !unit.base.is_ascii()
                && let Some(font) = faces.resolved(id)
            {
                unit.rise = rise_of(font);
            }
            let script = info.script;
            if let Some(active) = &mut run
                && active.extend(unit, id, rtl, script)
            {
                continue;
            }
            if let Some(active) = run.take() {
                active.finish(self, shaped, faces, fonts)?;
            }
            run = Some(Run { font: id, rtl, script, units: vec![unit] });
        }
        if let Some(active) = run {
            active.finish(self, shaped, faces, fonts)?;
        }
        Ok(())
    }
}

struct Cluster {
    probe: char,
    script: Script,
    invisible: bool,
    keys: Vec<char>,
}

impl Cluster {
    fn inspect(text: &str, base: char) -> Result<Self, String> {
        let inspect = move |text: &str| {
            let mut keys = if text.len() == base.len_utf8() { Vec::new() } else { coverage_keys(text) };
            keys.dedup();
            Self {
                probe: if text.contains('\u{fe0f}') {
                    representative_char_for_cluster(text).unwrap_or(base)
                } else {
                    base
                },
                script: cluster_script(text),
                invisible: invisible(text),
                keys,
            }
        };
        if text.len() < worker::LARGE {
            return Ok(inspect(text));
        }
        let owned = text.to_owned();
        worker::run(move || inspect(&owned))
    }
}

/// Formatting characters still have a logical byte position. Join controls
/// within a grapheme go to the shaper with their base.
fn invisible(cluster: &str) -> bool {
    cluster.chars().all(|ch| {
        is_composition_joiner(ch)
            || matches!(
                ch as u32,
                0x00ad | 0x061c | 0x200b | 0x200e | 0x200f | 0x202a..=0x202e | 0x2060..=0x206f | 0xfeff
            )
    })
}

/// Normally the base determines the font. If its font lacks a mark, try
/// the mark's binding for the complete grapheme. Keep the search bounded
/// even for an arbitrarily long sequence of combining characters.
fn cluster_font(
    info: &Cluster,
    face: &Realized,
    faces: &mut Faces,
    fonts: &mut Fonts<'_>,
) -> Result<Option<ResolvedFontId>, String> {
    let Some(id) = face.shaping_font(info.probe, faces, fonts) else { return Ok(None) };
    if info.keys.is_empty() {
        return Ok(Some(id));
    }
    let missing = |id, skip, faces: &Faces, fonts: &mut Fonts<'_>| -> Result<Option<char>, String> {
        let font = faces.resolved(id).ok_or("missing cluster font")?;
        let resolver = fonts.resolver().ok_or("missing font resolver")?;
        for (i, &ch) in info.keys.iter().enumerate() {
            if i.is_multiple_of(256) {
                romacs_layout_input::cancel::check()?;
            }
            if ch != skip && resolver.glyph_in_font(font, ch).is_none() {
                return Ok(Some(ch));
            }
        }
        Ok(None)
    };
    let Some(mark) = missing(id, info.probe, faces, fonts)? else { return Ok(Some(id)) };
    let Some(fallback) = face.shaping_font(mark, faces, fonts) else { return Ok(None) };
    Ok(missing(fallback, mark, faces, fonts)?.is_none().then_some(fallback))
}

impl Run {
    fn extend(&mut self, unit: Unit, id: ResolvedFontId, rtl: bool, script: Script) -> bool {
        if self.font != id || self.rtl != rtl || self.units.last().is_none_or(|last| last.end != unit.start) {
            return false;
        }
        let Some(script) = joined_script(self.script, script) else { return false };
        self.script = script;
        self.units.push(unit);
        true
    }

    fn finish(
        self,
        text: Piece<'_>,
        line: &mut ShapedLine,
        faces: &Faces,
        fonts: &mut Fonts<'_>,
    ) -> Result<(), String> {
        let Some(font) = faces.resolved(self.font) else { return Ok(()) };
        let Some(resolver) = fonts.resolver() else { return Ok(()) };
        let shaper = resolver.shaper();
        let mut units = self.units.as_slice();
        while !units.is_empty() {
            romacs_layout_input::cancel::check()?;
            if let Some(count) = line.shape(text, units, font, self.rtl, shaper)? {
                units = &units[count..];
            } else {
                // A missing glyph must not discard the rest of the run.
                let (failed, rest) = units.split_at(units.len().min(BATCH));
                if failed.len() > 1 {
                    for unit in failed {
                        romacs_layout_input::cancel::check()?;
                        line.shape(text, std::slice::from_ref(unit), font, self.rtl, shaper)?;
                    }
                }
                units = rest;
            }
        }
        Ok(())
    }
}

// Limit one call and the magnitude of the shaper's floating-point pen.
// Always shape past a prospective cut to see ligatures across it.
const BATCH: usize = 2048;

fn lam_alef(a: Unit, b: Unit) -> bool {
    a.base == 'ل' && matches!(b.base, 'ا' | 'أ' | 'إ' | 'آ' | 'ٱ')
}

/// Prefer a safe boundary near the end. In an unbroken joining word every
/// boundary may be unsafe. Keep whole shaping clusters and lam-alef, and
/// supply joining context on the next call.
fn cut(units: &[Unit], run: &ShapedRun, rtl: bool) -> usize {
    let mut contextual = None;
    for i in (BATCH - 64..BATCH).rev() {
        if lam_alef(units[i - 1], units[i]) {
            continue;
        }
        let offset = units[i].start - units[0].start;
        let found = run.glyphs.binary_search_by(|g| {
            let order = (g.cluster_start as usize).cmp(&offset);
            if rtl { order.reverse() } else { order }
        });
        if found.is_err() {
            continue;
        }
        if run.unsafe_breaks.binary_search_by_key(&offset, |&at| at as usize).is_err() {
            return i;
        }
        contextual.get_or_insert(i);
    }
    contextual.unwrap_or(BATCH)
}

/// A batch bounds the number of graphemes, but one grapheme can have
/// arbitrarily many marks. Keep even this case intact. Move the owned
/// shaping cache with the request so it reads the same font data.
fn shape_batch(
    shaper: &mut Shaper,
    font: &ResolvedFont,
    text: &str,
    range: std::ops::Range<usize>,
    rtl: bool,
) -> Result<Option<ShapedRun>, String> {
    let (before, after) = (&text[..range.start], &text[range.end..]);
    let batch = &text[range];
    if batch.len() < worker::LARGE {
        return Ok(shaper.shape_with_context(font, batch, font.pixel_size, rtl, before, after));
    }
    // HarfRust reads up to five scalars of context on each side.
    let before = before[before.floor_char_boundary(before.len().saturating_sub(20))..].to_owned();
    let after = after[..after.ceil_char_boundary(after.len().min(20))].to_owned();
    let (font, batch) = (font.clone(), batch.to_owned());
    let mut owned = std::mem::take(shaper);
    let (cache, result) = worker::run(move || {
        let result = owned.shape_with_context(&font, &batch, font.pixel_size, rtl, &before, &after);
        (owned, result)
    })?;
    *shaper = cache;
    Ok(result)
}

impl ShapedLine {
    fn shape(
        &mut self,
        piece: Piece<'_>,
        units: &[Unit],
        font: &ResolvedFont,
        rtl: bool,
        shaper: &mut Shaper,
    ) -> Result<Option<usize>, String> {
        let batch = &units[..units.len().min(BATCH)];
        let (start, end) = (batch[0].start, batch[batch.len() - 1].end);
        let range = start - piece.start..end - piece.start;
        let Some(run) = shape_batch(shaper, font, piece.text, range, rtl)? else { return Ok(None) };
        self.position(batch, run, rtl, units.len() > BATCH).map(Some)
    }

    fn position(&mut self, batch: &[Unit], run: ShapedRun, rtl: bool, more: bool) -> Result<usize, String> {
        // Bound scans and ink copies even for a single enormous grapheme.
        if run.glyphs.len() > 2 * BATCH {
            let owned = batch.to_vec();
            let (placed, count) = worker::run(move || {
                let mut placed = Self::default();
                let count = placed.place_batch(&owned, run, rtl, more);
                (placed, count)
            })?;
            self.cells.extend(placed.cells);
            self.glyph_bytes += placed.glyph_bytes;
            return Ok(count);
        }
        Ok(self.place_batch(batch, run, rtl, more))
    }

    fn place_batch(&mut self, batch: &[Unit], mut run: ShapedRun, rtl: bool, more: bool) -> usize {
        let start = batch[0].start;
        let count = if more { cut(batch, &run, rtl) } else { batch.len() };
        let kept = &batch[..count];
        if count < batch.len() {
            let limit = batch[count].start - start;
            let mut skipped = 0.0;
            run.glyphs.retain_mut(|g| {
                if g.cluster_start as usize >= limit {
                    skipped += g.x_advance;
                    return false;
                }
                g.x -= skipped;
                true
            });
        }
        self.place(kept, &run.glyphs, rtl);
        for pair in kept.windows(2) {
            if lam_alef(pair[0], pair[1])
                && run.unsafe_breaks.binary_search_by_key(&(pair[1].start - start), |&at| at as usize).is_ok()
            {
                self.join(pair[0], pair[1], rtl);
            }
        }
        count
    }

    /// Noto Naskh Arabic gives lam and alef separate advances, with each
    /// outline crossing into the other cell. Give both clips the complete
    /// ligature, preserving the font's own caret positions.
    fn join(&mut self, a: Unit, b: Unit, rtl: bool) {
        let [Some(first), Some(second)] = self.cells.get_disjoint_mut([&a.start, &b.start]) else { return };
        if first.cluster_end > first.end {
            return;
        }
        first.cluster_end = second.cluster_end;
        let (left, right) = if rtl { (second, first) } else { (first, second) };
        let mut ink = left.span.glyphs.to_vec();
        ink.extend(right.span.glyphs.iter().map(|g| ResolvedGlyph { x: g.x + left.width, ..g.clone() }));
        self.glyph_bytes += size_of_val(ink.as_slice());
        left.span.glyphs = ink.as_slice().into();
        for glyph in &mut ink {
            glyph.x -= left.width;
        }
        right.span.glyphs = ink.into();
    }

    /// The shaper returns visual order with monotone source clusters.
    /// Walk graphemes from the corresponding end, merging a split mark
    /// into its grapheme or collecting every letter of a ligature.
    fn place(&mut self, mut units: &[Unit], mut glyphs: &[ResolvedGlyph], rtl: bool) {
        let Some(first) = units.first() else { return };
        let start = first.start;
        let mut pen = 0.0;
        while !units.is_empty() && !glyphs.is_empty() {
            let (letters, count) = cluster_size(units, glyphs, start, rtl);
            let (part, rest) = if rtl {
                let (rest, part) = units.split_at(units.len() - letters);
                (part, rest)
            } else {
                units.split_at(letters)
            };
            let (ink, next) = glyphs.split_at(count);
            let right = ink.iter().fold(pen, |x, glyph| x + glyph.x_advance);
            self.divide(part, ink, rtl, pen.round(), right.round());
            pen = right;
            units = rest;
            glyphs = next;
        }
    }

    /// Subdivide at whole pixels. Each part carries the same ink shifted
    /// to its own origin so painting can clip it in the letter's color.
    fn divide(&mut self, units: &[Unit], ink: &[ResolvedGlyph], rtl: bool, left: f32, right: f32) {
        let Some(last) = units.last() else { return };
        let edge = |i| left + ((right - left) * px::count(i) / px::count(units.len())).round();
        for (index, unit) in units.iter().enumerate() {
            let i = if rtl { units.len() - index - 1 } else { index };
            let origin = edge(i);
            let glyphs = ink.iter().map(|glyph| ResolvedGlyph { x: glyph.x - origin, ..glyph.clone() }).collect();
            let span = ShapedSpan { base: unit.base, glyphs };
            self.glyph_bytes += size_of_val(ink) + 2 * size_of::<usize>();
            self.cells.insert(
                unit.start,
                ShapedCell { width: edge(i + 1) - origin, span, rise: unit.rise, end: unit.end, cluster_end: last.end },
            );
        }
    }
}

/// Smallest prefix of visual glyphs and graphemes sharing both boundaries.
fn cluster_size(units: &[Unit], glyphs: &[ResolvedGlyph], start: usize, rtl: bool) -> (usize, usize) {
    let (mut letters, mut count) = (1, 1);
    while letters <= units.len() && count <= glyphs.len() {
        let unit = units[if rtl { units.len() - letters } else { letters - 1 }];
        let glyph = &glyphs[count - 1];
        let (boundary, covered) = if rtl {
            (unit.start, start + glyph.cluster_start as usize)
        } else {
            (unit.end, start + glyph.cluster_end as usize)
        };
        if (rtl && covered < boundary || !rtl && covered > boundary) && letters < units.len() {
            letters += 1;
        } else if count < glyphs.len()
            && if rtl {
                start + glyphs[count].cluster_end as usize > boundary
            } else {
                start + (glyphs[count].cluster_start as usize) < boundary
            }
        {
            count += 1;
        } else {
            break;
        }
    }
    (letters, count)
}
