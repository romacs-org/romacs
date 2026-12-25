//! A window's view of its lines' rows: which rows show from its start, at
//! what y, where its text ends, where point is; and, for a paint, their
//! glyphs in the frame with the fringes, the line numbers, the cursor and
//! the bands around them. The rows come from the line cache; what depends
//! on the window (its start, its scroll, its height, point) is worked out
//! here on each layout, a row at a time.
use crate::faces::{self, Shows, Table};
use crate::fringe::{self, RowMarks};
use crate::line::{LineText, LineView, Lines};
use crate::rows::{Cache, drawn};
use crate::faces::Faces;
use crate::wrap::{Ask, Clip, Context, Mode, Pointed, Restart, Row as Wrapped, Started, Walk, Walked};
use crate::{CursorRect, Metrics, add_cursor, frozen, ink, px};
use romacs_display_protocol::frame_glyphs::{FrameGlyphBuilder, GlyphRowRole};
use romacs_display_protocol::{Color, DisplayWindowId, FaceId, FrameGlyphBuffer, Rect, TextBlock};
use std::ops::Not;
use crate::faces::Fonts;
use romacs_layout_input::{FaceHandle, Hscroll, LineNumbers, LineWrap, PointPlace, Row, Spacing, TextSlice, WindowEnd, WindowSnapshot};

/// What a layout works with beside its snapshot: the lines kept, the
/// faces realised, and the fonts.
pub(crate) struct Kept<'a, 'f> {
    pub(crate) cache: &'a mut Cache,
    pub(crate) faces: &'a mut Faces,
    pub(crate) fonts: &'a mut Fonts<'f>,
}

/// One line of a window's text in a pass: its entry's key, its bytes in
/// the text, and where its slots' table indexes are kept.
#[derive(Clone, Copy)]
struct Seen {
    key: u64,
    rtl: bool,
    start: usize,
    end: usize,
    newline: bool,
    slots: (usize, usize),
}

/// A window's lines as a pass reads them, each once.
struct Pass<'a> {
    snapshot: &'a WindowSnapshot,
    table: Table<'a>,
    view: LineView,
    /// The lines from the window start's line on, as far as read.
    lines: Lines<'a>,
    seen: Vec<Seen>,
    /// Each seen line's slots' table indexes, end to end.
    slots: Vec<u32>,
    /// What every face of the table shows in the window's whole text and
    /// its bands, once something asked.
    shown: Vec<Shows>,
    /// Faces kept regardless of text usage (band faces, fringe bitmaps, extends).
    keep: Vec<bool>,
    /// The first line's start.
    from: usize,
}

fn build_keep(snapshot: &WindowSnapshot) -> Vec<bool> {
    let mut keep = vec![false; snapshot.faces.len()];
    let mut mark = |index: usize| { if let Some(slot) = keep.get_mut(index) { *slot = true; } };
    if snapshot.header_line.is_some() { mark(snapshot.header_line_face.0 as usize); }
    if snapshot.mode_line.is_some() { mark(snapshot.mode_line_face.0 as usize); }
    for face in fringe::bitmap_faces(&snapshot.chrome) { mark(face); }
    for extend in &snapshot.text.extends { mark(extend.face.0 as usize); }
    keep
}

impl<'a> Pass<'a> {
    fn new(snapshot: &'a WindowSnapshot, from: usize) -> Self {
        Pass {
            snapshot, table: Table::new(&snapshot.faces), view: LineView::default(),
            lines: Lines::from(snapshot, from), seen: vec![], slots: vec![],
            shown: vec![], keep: build_keep(snapshot), from,
        }
    }

    /// Line N from the window start's line, read now if not yet.
    fn line(&mut self, n: usize, kept: &mut Kept) -> Result<Option<Seen>, String> {
        while self.seen.len() <= n {
            if !self.lines.next(&mut self.view, &mut self.table, kept.faces, kept.fonts)? { return Ok(None); }
            let seen = see(&self.view, self.snapshot, &mut self.slots, kept)?;
            self.seen.push(seen);
        }
        Ok(Some(self.seen[n]))
    }

    fn slots(&self, seen: &Seen) -> &[u32] { &self.slots[seen.slots.0..seen.slots.1] }

    /// The faces the window keeps whatever its text shows: a band's own
    /// face sets its height even where no character uses it, as the faces
    /// of the fringes' bitmaps set their colours, and an extend face
    /// paints with no character.
    fn keeps(&self, index: usize) -> bool {
        self.keep.get(index).copied().unwrap_or(false)
    }

    /// What each face of the table shows in the window: `face_text`, from
    /// the lines' own sets.
    fn shown(&mut self, kept: &mut Kept) -> Result<&[Shows], String> {
        if self.shown.is_empty() {
            let snapshot = self.snapshot;
            let mut shown = vec![Shows::default(); snapshot.faces.len()];
            // The continuation and truncation glyphs, in the default face.
            shown[0].add_text("\\$");
            // Every line: those above the window start's, then the rest.
            let mut above = Lines::from(snapshot, 0);
            let mut slots = vec![];
            while above_start(&mut above, &mut self.view, self.from, &mut self.table, kept)? {
                slots.clear();
                let seen = see(&self.view, snapshot, &mut slots, kept)?;
                merge(&mut shown, &kept.cache.line(seen.key), &slots);
            }
            let mut n = 0;
            while let Some(seen) = self.line(n, kept)? {
                merge(&mut shown, &kept.cache.line(seen.key), &self.slots[seen.slots.0..seen.slots.1]);
                n += 1;
            }
            for (band, face) in [(&snapshot.header_line, snapshot.header_line_face), (&snapshot.mode_line, snapshot.mode_line_face)] {
                if let Some(band) = band { crate::line::slice_shows(band, face.0 as usize, &mut shown); }
            }
            if let Some(numbers) = &snapshot.line_numbers {
                for face in [numbers.face, numbers.current] { shown[face.0 as usize].add_text("0123456789 "); }
            }
            // A display table's truncation and continuation glyphs show in
            // the default face, from whichever font has them.
            for glyph in snapshot.chrome.line_glyphs.into_iter().flatten() { shown[0].add_char(glyph); }
            self.shown = shown;
        }
        Ok(&self.shown)
    }

    fn publish(&mut self, frame: &mut FrameGlyphBuffer, base: u32, kept: &mut Kept) -> Result<faces::Published, String> {
        self.shown(kept)?;
        faces::publish(&mut self.table, &self.shown, &self.keep, (frame, base), self.snapshot.underline_rules, kept.faces, kept.fonts)
    }

    /// The metrics of the face at INDEX as the window realises it: zeros
    /// for a face it shows no character in and does not keep.
    fn metrics(&mut self, index: usize, kept: &mut Kept) -> Result<Metrics, String> {
        Ok(self.table.get(index, kept.faces, kept.fonts)?.metrics)
    }
}

/// Read the next line of LINES into VIEW when it starts before FROM.
fn above_start(lines: &mut Lines, view: &mut LineView, from: usize, table: &mut Table, kept: &mut Kept) -> Result<bool, String> {
    if lines.at() >= from { return Ok(false); }
    lines.next(view, table, kept.faces, kept.fonts)
}

/// VIEW's line as a pass keeps it, its slots' indexes added to SLOTS.
fn see(view: &LineView, snapshot: &WindowSnapshot, slots: &mut Vec<u32>, kept: &mut Kept) -> Result<Seen, String> {
    romacs_layout_input::cancel::check()?;
    let text = &snapshot.text.utf8[view.start..view.end];
    let key = kept.cache.key(view, text, snapshot.id)?;
    let from = slots.len();
    slots.extend_from_slice(&view.indexes);
    Ok(Seen { key, rtl: kept.cache.line(key).rtl(), start: view.start, end: view.end, newline: view.newline.is_some(), slots: (from, slots.len()) })
}

/// Add what LINE shows to SHOWN, by the table index SLOTS gives each slot.
fn merge(shown: &mut [Shows], line: &LineText, slots: &[u32]) {
    for (shows, &index) in line.shows.iter().zip(slots) {
        if shows.used { shown[index as usize].add(shows); }
    }
}

/// A row as a window shows it: the line it is of, the wrapped row, its
/// top, and the scroll and gutter of its line.
struct Placed {
    seen: Seen,
    row: Wrapped,
    y: f32,
    shift: f32,
    /// X of the truncation glyph on the side scrolled out of view.
    scroll_mark: Option<f32>,
}

impl Placed {
    /// The row as a block's box needs it, in a text AREA, no
    /// prefix before it when BARE.
    fn line(&self, area: Rect, bare: bool) -> crate::blocks::Line {
        let (seen, row) = (&self.seen, &self.row);
        let origin = area.x + if seen.rtl { self.shift } else { -self.shift };
        let text_end = if row.continued { seen.start + row.end } else { seen.end };
        crate::blocks::Line {
            bytes: seen.start + row.restart.at..text_end + usize::from(!row.continued && seen.newline), text_end,
            top: area.y + self.y, bottom: area.y + self.y + row.height,
            origin, left: bare.then_some(origin + row.x0), right: origin + row.pen, rtl: seen.rtl,
            row: row.ops.clone(), reordered: row.spans.is_some(),
        }
    }
}

/// What a window's rows come to: the journal, each row's marks, the rows
/// to paint, the cursor's rectangle, and whether the text's end was reached.
struct View {
    end: WindowEnd,
    marks: Vec<RowMarks>,
    placed: Vec<Placed>,
    cursor: Option<CursorRect>,
    reached_end: bool,
}

/// Shared line-wrapping geometry for both `window.rs` and `query.rs`.
pub(crate) struct WrapGeom {
    pub(crate) width: f32,
    pub(crate) truncate: bool,
    pub(crate) word: bool,
    pub(crate) special: char,
    pub(crate) left_glyph: char,
    glyphs_mark: [bool; 2],
    special_width: f32,
    dollar: f32,
    pub(crate) tab_width: u32,
    pub(crate) numbers_cell: f32,
    spacing: Spacing,
}

impl WrapGeom {
    #[expect(clippy::too_many_arguments, reason = "shared window wrap geometry computed once per pass")]
    pub(crate) fn new(
        width: u32, wrap: LineWrap, hscroll: Hscroll, (tab_width, spacing): (u32, Spacing),
        fringes: [u32; 2], line_glyphs: [Option<char>; 2], numbers_cell: f32,
        default: &faces::Realized, kept: &mut Kept,
    ) -> Self {
        let truncate = wrap == LineWrap::Truncate || !hscroll.is_zero();
        let word = wrap == LineWrap::Word && !truncate;
        let [truncation, continuation] = line_glyphs;
        let special = if truncate { truncation.unwrap_or('$') } else { continuation.unwrap_or('\\') };
        let glyphs_mark = fringes.map(|width| width == 0);
        let special_width = if glyphs_mark.contains(&true) { default.advance(special, kept.faces, kept.fonts) } else { 0.0 };
        let left_glyph = truncation.unwrap_or('$');
        let dollar = if glyphs_mark.contains(&true) { default.advance(left_glyph, kept.faces, kept.fonts) } else { 0.0 };
        Self { width: px::of(width), truncate, word, special, left_glyph, glyphs_mark, special_width, dollar, tab_width, numbers_cell, spacing }
    }

    /// Each missing fringe costs space on its own physical side. A
    /// continuation takes the left fringe in a right-to-left paragraph.
    pub(crate) fn directed(&self, mut context: Context, rtl: bool) -> Context {
        let leading = usize::from(rtl);
        context.glyphs_mark = self.glyphs_mark[1 - leading];
        context.last_x = self.width - if context.glyphs_mark { self.special_width } else { 0.0 };
        context.dollar = if self.glyphs_mark[leading] { self.dollar } else { 0.0 };
        context
    }

    pub(crate) fn context(&self, line_numbers: Option<&LineNumbers>, line_start: usize, shift: f32, ghosts: Option<std::rc::Rc<[u64]>>) -> Context {
        self.directed(Context {
            width: self.width,
            mode: if self.truncate { Mode::Truncate } else if self.word { Mode::Word } else { Mode::Window },
            last_x: self.width, glyphs_mark: false, special: self.special,
            left_glyph: self.left_glyph, dollar: 0.0, tab_width: self.tab_width,
            x0: gutter(line_numbers, self.numbers_cell, line_start).0,
            number_cell: self.numbers_cell, numbered: line_numbers.is_some(), shift, spacing: self.spacing, ghosts,
        }, false)
    }
}

/// The window's own inputs, read once.
struct Frame {
    body_height: f32,
    geom: WrapGeom,
    point_line: usize,
}

/// SNAPSHOT's checks before anything is laid out; true for a window
/// whose body has no width, which shows nothing.
pub(crate) fn validate(snapshot: &WindowSnapshot) -> Result<bool, String> {
    let text = &snapshot.text.utf8;
    if snapshot.height == 0
        || snapshot.faces.is_empty()
        || !text.is_char_boundary(snapshot.start_byte)
        || !text.is_char_boundary(snapshot.point_byte)
    {
        return Err("invalid snapshot dimensions, positions, face table or presentation".into());
    }
    // A body width of zero is legal, and refusing it would kill redisplay.
    //
    // `width` here is already the *body* width: the publisher subtracts the
    // margins (romacs-vm/src/window.rs). GNU validates margins once against
    // the window they are assigned to (src/window.c:8477), copies them to the
    // new window on split without re-validating (:5610-5612), and clamps the
    // resulting body width at zero under an explicit "Don't return a negative
    // value" (:1136-1137) -- redisplay continues. Measured on a 640px root at
    // an 8px cell: margins (30 . 30) leave a 160px body, and splitting into two
    // 320px windows leaves both bodies at 0 with redisplay still returning.
    //
    // So an empty body paints nothing and displays nothing, which makes
    // window-end equal window-start. Returning Err here instead propagated out
    // of the GUI loop and terminated redisplay -- the failure mode s121 was
    // repaired to prevent. A window whose *total* geometry does not fit its
    // parent is still rejected, by layout_frame's placement check.
    if snapshot.width == 0 { return Ok(true); }
    crate::validate_runs(&snapshot.text, snapshot.faces.len())?;
    validate_prefixes(snapshot)?;
    if !romacs_layout_input::blocks_fit(&snapshot.blocks, text, snapshot.faces.len()) { return Err("invalid block".into()); }
    if snapshot.stretches.windows(2).any(|w| w[0].byte >= w[1].byte)
        || snapshot.stretches.iter().any(|s| text.as_bytes().get(s.byte) != Some(&b' ')) {
        return Err("stretches out of order or not on a placeholder space".into());
    }
    if snapshot.images.windows(2).any(|w| w[0].byte >= w[1].byte)
        || snapshot.images.iter().any(|i| text.as_bytes().get(i.byte) != Some(&b' ')) {
        return Err("images out of order or not on a placeholder space".into());
    }
    for (band, face) in [(&snapshot.header_line, snapshot.header_line_face), (&snapshot.mode_line, snapshot.mode_line_face)] {
        let Some(band) = band else { continue };
        crate::validate_runs(band, snapshot.faces.len())?;
        if face.0 as usize >= snapshot.faces.len() || band.utf8.chars().any(char::is_control) {
            return Err("invalid mode-line face or control character".into());
        }
    }
    if let Some(numbers) = &snapshot.line_numbers
        && (numbers.face.0 as usize >= snapshot.faces.len() || numbers.current.0 as usize >= snapshot.faces.len()) {
        return Err("invalid line-number face".into());
    }
    if snapshot.text.extends.iter().any(|e| e.face.0 as usize >= snapshot.faces.len())
        || snapshot.text.extends.windows(2).any(|w| w[0].byte >= w[1].byte) {
        return Err("invalid extend face".into());
    }
    Ok(false)
}

fn validate_prefixes(snapshot: &WindowSnapshot) -> Result<(), String> {
    let text = &snapshot.text.utf8;
    let mut last = 0;
    for (i, run) in snapshot.prefixes.iter().enumerate() {
        crate::poll(i)?;
        if run.bytes.is_empty() || run.bytes.start < last || !text.is_char_boundary(run.bytes.start)
            || !(run.bytes.end == text.len() + 1 || text.is_char_boundary(run.bytes.end)) {
            return Err("invalid or overlapping row prefix ranges".into());
        }
        last = run.bytes.end;
        for value in [run.line.as_deref(), run.wrap.as_deref()].into_iter().flatten() {
            if let romacs_layout_input::Prefix::Text(chars) = value
                && chars.iter().any(|(_, face)| face.0 as usize >= snapshot.faces.len()) {
                return Err("invalid prefix face".into());
            }
        }
    }
    Ok(())
}

/// Line numbers take each row's first glyphs, its line's label or as many
/// blanks, in cells of their face: the gutter's width at BYTE, the label
/// when a row starting there starts its line, whether it is point's line.
pub(crate) fn gutter(line_numbers: Option<&LineNumbers>, cell: f32, byte: usize) -> (f32, Option<&str>, bool) {
    let Some(numbers) = line_numbers else { return (0.0, None, false) };
    let at = numbers.labels.partition_point(|(b, ..)| *b <= byte);
    match at.checked_sub(1).map(|i| &numbers.labels[i]) {
        Some((b, label, current)) if *b == byte => (px::count(label.len()) * cell, Some(label.as_str()), *current),
        Some((_, label, current)) => (px::count(label.len()) * cell, None, *current),
        None => (px::of(numbers.columns) * cell, None, false),
    }
}

/// What a layout does beside reporting rows. Only a whole paint allocates
/// face ids, starting after the last face of the previous window.
pub(crate) enum Paint<'a> {
    No,
    Whole(&'a mut FrameGlyphBuffer, &'a mut u32),
    Cursor(&'a mut FrameGlyphBuffer),
}

/// The body below the header line, its wrapping rules and its default metrics.
fn geometry(pass: &mut Pass, published: Option<&[Metrics]>, kept: &mut Kept) -> Result<(Frame, f32, Metrics), String> {
    let snapshot = pass.snapshot;
    let default = pass.table.get(0, kept.faces, kept.fonts)?;
    // A band is as tall as its tallest face.
    let mut band_height = |band: &Option<TextSlice>, face: FaceHandle| -> Result<f32, String> {
        let Some(band) = band else { return Ok(0.0) };
        let mut height = 0.0f32;
        for index in std::iter::once(face.0 as usize).chain(band.face_runs.iter().map(|run| run.face.0 as usize)) {
            height = height.max(window_metrics(pass, index, published, kept)?.1);
        }
        Ok(height)
    };
    let header = band_height(&snapshot.header_line, snapshot.header_line_face)?;
    let mode = band_height(&snapshot.mode_line, snapshot.mode_line_face)?;
    let body_height = (px::of(snapshot.height) - header - mode).max(0.0);
    let numbers_cell = match &snapshot.line_numbers {
        Some(numbers) => window_metrics(pass, numbers.face.0 as usize, published, kept)?.2,
        None => 0.0,
    };
    let geom = WrapGeom::new(
        snapshot.width, snapshot.wrap, snapshot.hscroll, (snapshot.tab_width, snapshot.spacing),
        [snapshot.chrome.left_fringe, snapshot.chrome.right_fringe], snapshot.chrome.line_glyphs,
        numbers_cell, &default, kept,
    );
    // Point's line uses the horizontal scroll of point's row.
    let point_line = snapshot.text.utf8[..snapshot.point_byte].rfind('\n').map_or(0, |at| at + 1);
    Ok((Frame { body_height, geom, point_line }, header, default.metrics))
}

/// Lay SNAPSHOT's window out and report its rows (`WindowEnd`), painting
/// as PAINT says at OX, TOP with ink reaching into PADDING beside its box.
pub(crate) fn append_window(snapshot: &WindowSnapshot, mut paint: Paint<'_>, kept: &mut Kept, (ox, top): (f32, f32), padding: ink::Room,
                            cursor: Option<(bool, Color)>) -> Result<WindowEnd, String> {
    if validate(snapshot)? {
        return Ok(WindowEnd { id: snapshot.id, end: snapshot.start_byte, visible_end: snapshot.start_byte, body_height: 0.0, rows: vec![], visual_spans: vec![], origin_y: 0.0, point: None });
    }
    let line_start = snapshot.text.utf8[..snapshot.start_byte].rfind('\n').map_or(0, |at| at + 1);
    let mut pass = Pass::new(snapshot, line_start);
    let published = match &mut paint {
        Paint::Whole(frame, next) => Some(pass.publish(frame, **next, kept)?),
        Paint::No | Paint::Cursor(_) => None,
    };
    let (layout, header, default) = geometry(&mut pass, published.as_ref().map(|p| p.metrics.as_slice()), kept)?;
    let (oy, body_height) = (top + header, layout.body_height);
    let window = DisplayWindowId::new(i64::try_from(snapshot.id).map_err(|e| e.to_string())?);
    let spaced = spaced(snapshot.spacing, default);
    let mut view = rows(snapshot, &layout, &mut pass, spaced, published.is_some(), kept)?;
    view.end.origin_y = oy;
    let (frame, next_face) = match paint {
        Paint::No => return Ok(view.end),
        Paint::Cursor(frame) => {
            add_cursor(frame, snapshot, (ox, oy, body_height), cursor, view.cursor);
            return Ok(view.end);
        }
        Paint::Whole(frame, next) => (frame, next),
    };
    let faces::Published { metrics, glyphless, next } = published.expect("a paint published its faces");
    let face_base = *next_face;
    let frame = &mut FrameGlyphBuilder::new(frame);
    if face_base == 0 { frame.char_height = default.1; frame.char_width = default.2; }
    let ids = frozen::Ids { base: face_base, len: u32::try_from(snapshot.faces.len()).map_err(|e| e.to_string())? };
    let area = Rect::new(ox, oy, px::of(snapshot.width), body_height);
    frame.set_draw_context(window, GlyphRowRole::Text, Some(area));
    let placing = frozen::Window { id: window, area, room: ink::Room::of(&snapshot.chrome, padding), ids };
    if !snapshot.blocks.is_empty() { std::sync::Arc::make_mut(&mut frame.blocks).extend(blocks(snapshot, &layout, (window, area), &view.placed, &mut pass, kept)?); }
    for placed in view.placed {
        let rtl = placed.seen.rtl;
        let origin = (if rtl { ox + placed.shift } else { ox - placed.shift }, oy + placed.y);
        let cut = (placed.shift > 0.0, !placed.row.continued && placed.row.truncated);
        let cut = if rtl { (cut.1, cut.0) } else { cut };
        if let Some(row) = placed.row.ops { frozen::place(frame, (row, pass.slots(&placed.seen)), (origin, cut.0, cut.1), &placing, kept.fonts); }
        if let Some(x) = placed.scroll_mark {
            crate::glyph(frame, layout.geom.left_glyph, ox + x, oy + placed.y, spaced, FaceId::new(face_base));
        }
    }
    let chrome = crate::chrome::Chrome { snapshot, window, area, face_base, metrics: &metrics, glyphless: &glyphless };
    let above = chrome.paint(frame, &view.end.rows, &view.marks, view.reached_end, (cursor, view.cursor), (top, header))?;
    *next_face = next.max(above);
    Ok(view.end)
}

/// The metrics of a face with SPACING.
pub(crate) fn spaced(spacing: Spacing, (ascent, height, cell, space): Metrics) -> Metrics {
    let (ascent, height) = spacing.pad((ascent, height));
    (ascent, height, cell, space)
}

/// The boxes of SNAPSHOT's blocks in WINDOW's text AREA, on the rows PLACED
/// there. Only a byte inside a row is looked for by walking it.
fn blocks(snapshot: &WindowSnapshot, frame: &Frame, (window, area): (DisplayWindowId, Rect), placed: &[Placed], pass: &mut Pass, kept: &mut Kept) -> Result<Vec<TextBlock>, String> {
    let Some(gutter) = placed.first().map(|first| first.row.x0) else { return Ok(vec![]) };
    let lines: Vec<_> = placed.iter().map(|placed| placed.line(area, snapshot.prefixes.is_empty())).collect();
    crate::blocks::boxes(snapshot, (window, area, gutter), &lines, &mut |at, byte| {
        let Placed { seen, row, .. } = &placed[at];
        let context = context_of(snapshot, frame, pass, seen, kept)?;
        let shown = Shown { seen: *seen, layout: 0, context, point: None, body: frame.body_height, paint: false };
        let pointed = shown.probe(kept, &row.restart, byte - seen.start)?;
        Ok(pointed.map_or(lines[at].right, |p| lines[at].origin + p.place.line_x - row.restart.continued))
    })
}

/// The metrics the window gives the face at INDEX: PUBLISHED's when a
/// paint published its faces, else what a paint would publish.
fn window_metrics(pass: &mut Pass, index: usize, published: Option<&[Metrics]>, kept: &mut Kept) -> Result<Metrics, String> {
    if let Some(metrics) = published { return Ok(metrics[index]); }
    // A character of the bands or the text shows in nearly every face a
    // window names; only one that none does answers zeros.
    if index == 0 || pass.keeps(index) || pass.shown(kept)?[index].used { pass.metrics(index, kept) } else { Ok((0.0, 0.0, 0.0, 0.0)) }
}

/// The context SEEN's line is laid out in for this window.
fn context_of(snapshot: &WindowSnapshot, frame: &Frame, pass: &mut Pass, seen: &Seen, kept: &mut Kept) -> Result<Context, String> {
    let shift = px::of(if seen.start == frame.point_line { snapshot.hscroll.point_row } else { snapshot.hscroll.rows });
    // A slot whose face no character of the window shows in answers no
    // metrics; only a line with a slot that shows no character can have one.
    let mut ghosts = None;
    if kept.cache.line(seen.key).ghostly {
        let slots = pass.slots(seen).to_vec();
        let mut bits = vec![0u64; slots.len().div_ceil(64)];
        for (slot, &index) in slots.iter().enumerate().skip(1) {
            if !pass.keeps(index as usize) && !pass.shown(kept)?[index as usize].used { bits[slot / 64] |= 1 << (slot % 64); }
        }
        ghosts = bits.iter().any(|&word| word != 0).then(|| bits.into());
    }
    let context = frame.geom.context(snapshot.line_numbers.as_ref(), seen.start, shift, ghosts);
    Ok(frame.geom.directed(context, seen.rtl))
}

/// Where a line's next row for a window comes from: the line's own row at
/// an index; a walk from a state, for the rows after a window start that
/// broke one; nowhere, after the line's last.
#[derive(Clone, Copy)]
enum Next { Kept(usize), Loose(Restart), Done }

/// A row got for a window, point on it when it is there, and what follows it.
struct Got {
    row: Wrapped,
    pointed: Option<Pointed>,
    next: Next,
}

/// One line being shown.
struct Shown {
    seen: Seen,
    layout: usize,
    context: Context,
    /// Point's byte in the line, when it is in it.
    point: Option<usize>,
    body: f32,
    paint: bool,
}

impl Shown {
    fn len(&self) -> usize { self.seen.end - self.seen.start }

    /// Point when it is on ROW: within it, or at the line's end on its last row.
    fn on(&self, row: &Wrapped) -> Option<usize> {
        self.point.filter(|&point| row.restart.at <= point && (point < row.end || (!row.continued && point == self.len())))
    }

    /// Walk the line: WITH is given the walk.
    fn walk<T>(&self, kept: &mut Kept, with: impl FnOnce(&mut Walk) -> T) -> T {
        let line = kept.cache.line(self.seen.key);
        let mut walk = Walk { line: &line, context: &self.context, faces: kept.faces, fonts: kept.fonts.reborrow() };
        with(&mut walk)
    }

    /// A top cut that drops a glyph can also change the settled baseline.
    /// Walk the row again for its place unless every glyph survives.
    fn kept(&self, kept: &mut Kept, index: usize, y: f32) -> Result<Option<Got>, String> {
        let clip = Clip { y, body: self.body };
        let Some(row) = kept.cache.row(self.seen.key, self.layout, index, self.paint.then_some(clip), kept.faces, kept.fonts)? else { return Ok(None) };
        let next = if row.continued { Next::Kept(index + 1) } else { Next::Done };
        if clip.keeps(&row) {
            let pointed = self.on(&row).map(|point| self.probe(kept, &row.restart, point)).transpose()?.flatten();
            return Ok(Some(Got { row, pointed, next }));
        }
        let (row, _, pointed) = self.loose(kept, &row.restart, false, y)?;
        Ok(Some(Got { row, pointed, next }))
    }

    /// Where POINT is on the row from RESTART, all of it in view.
    fn probe(&self, kept: &mut Kept, restart: &Restart, point: usize) -> Result<Option<Pointed>, String> {
        self.walk(kept, |walk| {
            let standing = walk.standing(restart, false);
            Ok(match walk.row(&standing, restart, Ask { point: Some(point), ..Ask::default() })? {
                Walked::Row { point, .. } => point,
                Walked::At(_) => None,
            })
        })
    }

    /// The row from RESTART at Y, walked for this place and kept nowhere:
    /// with what follows it and point when it is on it. MIXED: a glyph of
    /// another font's metrics was on the rows above the window's start.
    fn loose(&self, kept: &mut Kept, restart: &Restart, mixed: bool, y: f32) -> Result<(Wrapped, Option<Restart>, Option<Pointed>), String> {
        let clip = Some(Clip { y, body: self.body });
        let point = self.point;
        self.walk(kept, |walk| {
            let standing = walk.standing(restart, mixed);
            let (row, next, pointed, _) = drawn(walk, &standing, restart, &Ask { clip, point, ..Ask::default() }, false)?;
            Ok((row, next, pointed))
        })
    }

    /// The row after a loose one that left NEXT: the line's own again when
    /// one of them starts there in that state.
    fn after(&self, kept: &mut Kept, next: Option<Restart>) -> Result<Next, String> {
        let Some(next) = next else { return Ok(Next::Done) };
        Ok(match kept.cache.find(self.seen.key, self.layout, &next, kept.faces, kept.fonts)? {
            Some(index) => Next::Kept(index),
            None => Next::Loose(next),
        })
    }

    /// The next row of the line at Y.
    fn next(&self, kept: &mut Kept, next: Next, y: f32) -> Result<Option<Got>, String> {
        match next {
            Next::Done => Ok(None),
            Next::Kept(index) => self.kept(kept, index, y),
            Next::Loose(restart) => {
                let (row, next, pointed) = self.loose(kept, &restart, false, y)?;
                Ok(Some(Got { row, pointed, next: self.after(kept, next)? }))
            }
        }
    }

    /// Point placed at the first byte of the row NEXT would give: a row
    /// below the text area, whose first character the frame-at-once loop
    /// still read.
    fn place_at(&self, kept: &mut Kept, next: Next) -> Result<Option<PointPlace>, String> {
        let restart = match next {
            Next::Kept(index) => {
                let Some(row) = kept.cache.row(self.seen.key, self.layout, index, None, kept.faces, kept.fonts)? else { return Ok(None) };
                row.restart
            }
            Next::Loose(restart) => restart,
            Next::Done => return Ok(None),
        };
        if self.point != Some(restart.at) { return Ok(None); }
        Ok(self.probe(kept, &restart, restart.at)?.map(|pointed| pointed.place))
    }
}

/// A window's first row when its start is inside a line: how it began,
/// the row, and the y the rows above leave it at.
struct Start {
    started: Started,
    got: Got,
    y: f32,
}

/// The first row a window shows whose start is AT, inside SHOWN's line,
/// as the frame-at-once loop finds it: from the state the rows above the
/// start leave. TOP is the text area's top less the window's vscroll.
#[expect(clippy::float_cmp, reason = "layout coordinates are whole pixels, compared as the frame-at-once loop compared them")]
fn start_inside(shown: &Shown, kept: &mut Kept, at: usize, top: f32) -> Result<Start, String> {
    let (key, layout) = (shown.seen.key, shown.layout);
    let index = kept.cache.locate(key, layout, at, kept.faces, kept.fonts)?;
    let row = kept.cache.row(key, layout, index, None, kept.faces, kept.fonts)?.expect("a line has the row that holds its byte");
    let (mixed, raw_above) = kept.cache.above(key, layout, index);
    // The usual start: where a row of the line begins after a row with
    // some width, no glyph of another font's metrics above it (or a row
    // settled whatever is above).
    let held = if row.restart.at == at && index > 0 {
        let held = kept.cache.row(key, layout, index - 1, None, kept.faces, kept.fonts)?.expect("the row above");
        if held.pen != held.x0 {
            if !mixed || row.settled.is_some() {
                let got = shown.kept(kept, index, top)?.expect("the row");
                return Ok(Start { started: Started::Broke, got, y: top });
            }
            let (row, next, pointed) = shown.loose(kept, &row.restart, true, top)?;
            let next = shown.after(kept, next)?;
            return Ok(Start { started: Started::Broke, got: Got { row, pointed, next }, y: top });
        }
        held
    } else { row };
    // The state at the start, read off the row that holds it.
    let seeded = if row_is_above(&held, at) { kept.cache.above(key, layout, index - 1).0 } else { mixed };
    let standing = shown.walk(kept, |walk| crate::rows::standing_at(walk, &held.restart, at, seeded))?;
    // Where no row is drawn before the text ends, the pen's y is where the
    // rows above left it.
    let raw_above = if row_is_above(&held, at) { raw_above - held.raw_height } else { raw_above };
    let point = shown.point;
    let restart = Restart { at, ..held.restart };
    let (row, next, pointed, started) = shown.walk(kept, |walk| {
        drawn(walk, &standing, &restart, &Ask { clip: Some(Clip { y: top, body: shown.body }), point, starting: true, ..Ask::default() }, false)
    })?;
    let y = if started == Started::Never && shown.seen.newline.not() { top + raw_above } else { top };
    let (row, pointed) = if y == top { (row, pointed) } else {
        // The pen's y differs from where it was walked: walk it there.
        let (row, _, pointed, _) = shown.walk(kept, |walk| drawn(walk, &standing, &restart, &Ask { clip: Some(Clip { y, body: shown.body }), point, starting: true, ..Ask::default() }, false))?;
        (row, pointed)
    };
    let next = shown.after(kept, next)?;
    Ok(Start { started, got: Got { row, pointed, next }, y })
}

/// Whether HELD, the row a start state is read off, ends at AT: the row
/// above the one AT begins.
fn row_is_above(held: &Wrapped, at: usize) -> bool { held.end == at && held.continued }

/// The rows SNAPSHOT's window shows from its start, in the window's
/// inputs FRAME; with their glyphs when PAINT.
// SMELL(long-function): the frame-at-once loop's view of the rows, kept in its order.
#[allow(clippy::too_many_lines, reason = "the frame-at-once loop's view of the rows, kept in its order")]
fn rows(snapshot: &WindowSnapshot, frame: &Frame, pass: &mut Pass, default: Metrics, paint: bool, kept: &mut Kept) -> Result<View, String> {
    let text_len = snapshot.text.utf8.len();
    let body = frame.body_height;
    let top = -px::of(snapshot.vscroll_px);
    let mut y = top;
    let mut end_byte = snapshot.start_byte;
    let mut visible_end = snapshot.start_byte;
    let fully_visible = |y: f32, height: f32| y >= 0.0 && y + height <= body;
    let (mut rows, mut marks, mut placed, mut visual_spans) = (vec![], vec![], vec![], Vec::new());
    let (mut place, mut cursor): (Option<PointPlace>, Option<CursorRect>) = (None, None);
    let mut n = 0;
    let reached_end = 'lines: loop {
        let Some(seen) = pass.line(n, kept)? else { break 'lines end_byte == text_len };
        n += 1;
        let context = context_of(snapshot, frame, pass, &seen, kept)?;
        let layout = kept.cache.layout(seen.key, &context);
        let in_line = (seen.start..=seen.end).contains(&snapshot.point_byte).then(|| snapshot.point_byte - seen.start);
        let shown = Shown { seen, layout, context, point: in_line, body, paint };
        let wrapped = kept.cache.counts.rows_wrapped;
        let at = (snapshot.start_byte > seen.start).then(|| snapshot.start_byte - seen.start);
        let (mut first, mut next) = (None, Next::Kept(0));
        let mut row_start = seen.start;
        if let Some(at) = at {
            let start = start_inside(&shown, kept, at, top)?;
            y = start.y;
            row_start = snapshot.start_byte;
            if start.y >= body {
                // Nothing shows: what the loop read before it saw that.
                match start.started {
                    Started::Row | Started::InPlace => {}
                    Started::Broke => place = start.got.pointed.filter(|_| in_line == Some(at)).map(|p| p.place),
                    Started::Forced => {
                        end_byte = snapshot.start_byte + snapshot.text.utf8[snapshot.start_byte..].chars().next().map_or(0, char::len_utf8);
                        place = start.got.pointed.filter(|_| in_line == Some(at)).map(|p| p.place);
                    }
                    Started::Never => {
                        place = start.got.pointed.filter(|_| !seen.newline || in_line != Some(shown.len())).map(|p| p.place);
                        if !seen.newline { end_byte = text_len; }
                    }
                }
                count(kept, wrapped);
                break 'lines end_byte == text_len;
            }
            first = Some((start.got, true));
        } else if y >= body {
            // The line's first character is read and nothing more.
            if seen.end == seen.start && !seen.newline && snapshot.point_byte == text_len {
                place = shown.probe(kept, &Restart::start((default.0, default.1)), 0)?.map(|p| p.place);
            }
            count(kept, wrapped);
            break 'lines end_byte == text_len;
        }
        loop {
            let (got, starts) = match first.take() {
                Some(first) => first,
                None => match shown.next(kept, next, y)? { Some(got) => (got, false), None => break },
            };
            let Got { row, pointed, next: after } = got;
            next = after;
            let (last, row_height) = (!row.continued, row.height);
            let ends_text = last && !seen.newline;
            let row_end = if !last { seen.start + row.end } else if seen.newline { seen.end + 1 } else { text_len };
            if visible_end == row_start && fully_visible(y, row.raw_height) {
                visible_end = if ends_text { text_len + 1 } else { row_end };
            }
            end_byte = row_end;
            if let Some(runs) = row.spans.as_deref() { visual_spans.extend(runs.iter().map(|r| row_start + r.start..row_start + r.end)); }
            if pointed.is_some() { place = pointed.map(|p| p.place); }
            if !ends_text || y < body {
                let shift = shown.context.shift;
                let scrolled = shift > 0.0 && (seen.newline || row_start < text_len);
                rows.push(Row { start: row_start, y, height: row_height });
                let continuation = starts || row.restart.continuation;
                let mark = if last { RowMarks::last(continuation, scrolled, row.truncated) } else { RowMarks::wrapped(continuation) };
                marks.push(mark.directed(seen.rtl));
                if let Some(pointed) = pointed {
                    let (dy, height) = pointed.cursor(&row);
                    cursor = Some((pointed.rect.0, y + dy, pointed.rect.1, height, pointed.rect.3, pointed.cell, pointed.rtl));
                }
                if paint { placed.push(shown.placed(row, y, last && scrolled && y + default.1 > 0.0)); }
            } else if let Some(pointed) = pointed {
                cursor = Some((pointed.rect.0, y, pointed.rect.1, pointed.rect.2, pointed.rect.3, pointed.cell, pointed.rtl));
            }
            y += row_height;
            if ends_text { count(kept, wrapped); break 'lines true; }
            if last { break; }
            row_start = row_end;
            if y >= body {
                // The character the next row starts with is read: point
                // there is placed.
                if let Some(at) = shown.place_at(kept, next)? { place = Some(at); }
                count(kept, wrapped);
                break 'lines false;
            }
        }
        count(kept, wrapped);
    };
    Ok(View { end: WindowEnd { id: snapshot.id, end: end_byte, visible_end, body_height: body, rows, visual_spans, origin_y: 0.0, point: place }, marks, placed, cursor, reached_end })
}

impl Shown {
    fn placed(&self, row: Wrapped, y: f32, scrolled: bool) -> Placed {
        let width = self.context.left_mark();
        let scroll_mark = (scrolled && width > 0.0).then_some(if self.seen.rtl { self.context.width - width } else { row.x0 });
        Placed { seen: self.seen, y, shift: self.context.shift, scroll_mark, row }
    }
}

/// Count the line a window just showed: laid out when a row of it was
/// wrapped since BEFORE, else served.
fn count(kept: &mut Kept, before: u64) {
    let counts = &mut kept.cache.counts;
    if counts.rows_wrapped > before { counts.lines_laid += 1; } else { counts.lines_served += 1; }
}

#[test]
fn invalid_placeholder_offset_is_rejected_without_overflow() {
    use romacs_layout_input::{Stretch, StretchWidth};
    let mut snapshot = crate::metrics_snapshot(&crate::test_fonts::face("monospace", 16.0));
    snapshot.stretches.push(Stretch { byte: usize::MAX, width: StretchWidth::AlignTo(1), tree: None, rule: None });
    assert!(crate::window::validate(&snapshot).is_err());
}
