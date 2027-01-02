//! A window's text converted from its buffer once a redisplay (`Walk`).
//!
//! Redisplay asks for a window's text up to three times a cycle: point
//! visibility lays the window out from its old start, a scroll measures
//! the rows above point, and the publication converts it from its new
//! start. Each asks for rows the others converted. The rows the first
//! question needs are converted and kept while the window is redisplayed,
//! and no longer, under what the conversion read (`WalkKey`), and dropped
//! when redisplay's own Lisp runs, whatever that touched: an iterator reads
//! variables and tables no key holds. A later question whose text starts where
//! the walk started or at one of its row starts reads its rows from the
//! walk, and only what lies past the walk's end is converted, and added;
//! one that starts above it, at a row start, converts only the rows above.
//!
//! A row start is the byte after a newline the walk showed as itself,
//! neither hidden nor replaced. GNU's iterator stops there as it stops at
//! the start of a walk, finding nothing new where no property or overlay
//! changes (`handle_stop`), so a walk from a row start delivers what the
//! longer walk delivered from there. What a walk shows up to a byte never
//! depends on where it goes on to stop, so any end of a question slices.
//!
//! The walk is the window's text in the form a snapshot publishes, before
//! what the question's own start and point decide: where the display
//! starts and point shows, the row at ZV extending the default face, and
//! the line numbers (a window showing them is converted for each question,
//! as their width depends on point).
mod coverage;
mod marks;
mod octets;
use crate::terminal::binding::TerminalBinding;
use coverage::Input;
pub(super) use coverage::Screen;
use marks::{CURSOR, Marks, OWN, REPLACES};
pub(super) use marks::{Elements, Published};
use super::region::{Faced, Highlight, Painted, Region, Runs};
use super::{
    ByteOffset, ElementFaces, FaceHandle, FaceTable, Result, ShownKey, ShownText, TableRef,
    TextSlice, Value, Vm, WindowFaces, decorated, films, mini_window,
};
use crate::coordinates::CharOffset;
use romacs_layout_input::{Extend, FilmRun, InlineImage, RowIndicator, Stretch};
use std::collections::HashMap;

/// What converting a window's rows reads besides the rows: its key with
/// what chooses the rows cleared (start, height, scroll), how it shows
/// the region, and whether it shows display elements or characters.
#[derive(Clone, PartialEq, romacs_snapshot::Snapshot)]
pub(super) struct WalkKey {
    shown: ShownKey,
    /// Horizontal scrolling can suppress U+200B word breaks without an edit.
    word_wrap: bool,
    highlight: Highlight,
    elements: bool,
    /// The evaluator entries the bands made: no row outlives Lisp that
    /// redisplay runs, as fontification's drops them (`fontify_range`).
    evals: u64,
}

/// A `:relative-width` space at DISPLAY, as wide as FACTOR times C's glyph.
#[derive(Clone, Copy, romacs_snapshot::Snapshot)]
struct Relative {
    display: usize,
    face: FaceHandle,
    c: char,
    factor: f64,
}

/// A window's text converted from buffer byte FROM up to TO, in the
/// elements GNU's iterator delivers (ELEMENTS) or as the buffer's
/// characters, at display offsets from FROM's.
#[derive(romacs_snapshot::Snapshot)]
pub(super) struct Walk {
    key: Option<WalkKey>,
    /// The table its faces' handles index, which filling starts over: a
    /// publication goes through this one, as the conversion did.
    table: TableRef,
    elements: bool,
    from: usize,
    to: usize,
    /// TO is a row start: a walk from TO continues this one.
    open: bool,
    /// The text, without the extension of the row at ZV.
    text: TextSlice,
    /// The faces TEXT has selected, where the region is laid over it.
    lit: Option<Runs>,
    /// Which buffer bytes the elements show, without the end's.
    segments: Vec<mini_window::Segment>,
    stretches: Vec<Stretch>,
    images: Vec<InlineImage>,
    /// Anchored in buffer bytes until a question slices the walk.
    indicators: Vec<RowIndicator>,
    wrap_flips: Vec<usize>,
    films: Vec<FilmRun>,
    relative: Vec<Relative>,
    marks: Marks,
    /// Each row start past FROM: its display byte and buffer byte.
    rows: Vec<(usize, usize)>,
    /// The merged faces the conversion realized, by `face` value.
    merged: Vec<(u64, FaceHandle)>,
    /// The `face` values it realized, lists and symbols: the lists are what
    /// the window reads of them (Gnus changes one in place).
    faces: Vec<u64>,
}

/// What one question asks of a window's text: the buffer bytes SHOWN,
/// where its display starts (`START_BYTE`, START) and point (`POINT_BYTE`,
/// POINT), and whether SHOWN reaches ZV.
#[derive(Clone)]
pub(super) struct Question {
    pub shown: std::ops::Range<usize>,
    pub start_byte: usize,
    pub start: i64,
    pub point_byte: usize,
    pub point: i64,
    pub at_zv: bool,
    pub screen: Option<Screen>,
}

/// The faces a window's text shows in: its table's, with a terminal's
/// default colours where its buffer shows a terminal.
fn window_faces(ft: &FaceTable, terminal: Option<&TerminalBinding>) -> WindowFaces {
    let mut faces = WindowFaces::new(ft);
    if let Some(binding) = terminal {
        if let Some(color) = binding.default_colors[0] { faces.default.foreground = color; }
        if let Some(color) = binding.default_colors[1] { faces.default.background = color; }
    }
    faces
}

/// The segments covering display bytes FROM..TO, cut there and counted
/// from FROM: a run of the buffer's text cut keeps the bytes it shows.
fn segments_in(segments: &[mini_window::Segment], from: usize, to: usize) -> Vec<mini_window::Segment> {
    if from >= to { return vec![]; }
    let first = segments.partition_point(|s| s.display + s.len <= from);
    segments[first..].iter().take_while(|s| s.display < to).map(|s| {
        let (start, end) = (s.display.max(from), (s.display + s.len).min(to));
        let buffer = if s.string { s.buffer } else { s.buffer + (start - s.display) };
        mini_window::Segment { display: start - from, buffer, len: end - start, string: s.string }
    }).collect()
}

/// The items of ITEMS at display bytes FROM..TO, by AT, moved to start at FROM.
fn within<T: Copy>(items: &[T], from: usize, to: usize, at: impl Fn(&T) -> usize, moved: impl Fn(T, usize) -> T) -> Vec<T> {
    let first = items.partition_point(|item| at(item) < from);
    items[first..].iter().take_while(|item| at(item) < to).map(|&item| moved(item, at(&item) - from)).collect()
}

impl Walk {
    pub(super) fn skipped_condition_in(&self, shown: &ShownText) -> bool {
        let runs = &self.marks.skipped_conditions;
        let first = runs.partition_point(|run| run.end <= shown.range.start);
        runs.get(first).is_some_and(|run| run.start < shown.range.end || (shown.at_zv && run.start == shown.range.end))
    }

    /// Its faces' handles index TABLE.
    pub(super) fn shows_in(&self, table: &TableRef) -> bool { self.table.id() == table.id() }
    /// A walk can answer a question whose text starts at FROM.
    fn starts_row(&self, from: usize) -> bool {
        from == self.from || self.rows.binary_search_by_key(&from, |&(_, buffer)| buffer).is_ok()
    }
    /// The display byte FROM, a row start, shows at.
    fn display_of(&self, from: usize) -> usize {
        if from == self.from { return 0; }
        self.rows.binary_search_by_key(&from, |&(_, buffer)| buffer).map_or(0, |at| self.rows[at].0)
    }

    /// MORE, the walk from this one's end, added to it.
    fn extend(&mut self, mut more: Walk) {
        let shift = self.text.utf8.len();
        self.text.utf8.push_str(&more.text.utf8);
        let mut own = Runs::take(&mut self.text);
        own.append(Runs::take(&mut more.text), shift);
        own.put(&mut self.text);
        if let (Some(lit), Some(more)) = (&mut self.lit, more.lit) { lit.append(more, shift); }
        self.text.raw.extend(more.text.raw.iter().map(|&r| r + shift));
        let mut segments = more.segments.into_iter().map(|s| mini_window::Segment { display: s.display + shift, ..s });
        if let (Some(last), Some(first)) = (self.segments.last_mut(), segments.next()) {
            let joins = !last.string && !first.string && last.buffer + last.len == first.buffer && last.display + last.len == first.display;
            if joins { last.len += first.len; } else { self.segments.push(first); }
        }
        self.segments.extend(segments);
        self.stretches.extend(more.stretches.iter().map(|s| Stretch { byte: s.byte + shift, ..*s }));
        self.indicators.extend(more.indicators);
        self.images.extend(more.images.iter().map(|i| InlineImage { byte: i.byte + shift, ..*i }));
        self.wrap_flips.extend(more.wrap_flips.iter().map(|&w| w + shift));
        self.films.extend(more.films.into_iter().map(|run| FilmRun { bytes: run.bytes.start + shift..run.bytes.end + shift, ..run }));
        self.relative.extend(more.relative.iter().map(|r| Relative { display: r.display + shift, ..*r }));
        self.marks.extend(more.marks, shift);
        self.rows.extend(more.rows.iter().map(|&(d, b)| (d + shift, b)));
        self.merged.extend(more.merged);
        self.faces.extend(more.faces);
        (self.to, self.open) = (more.to, more.open);
    }

    /// The display bytes and marks of the question's text, which ends
    /// before the first element at or past TO (position), unless TO is
    /// ZV, where the walk ends too.
    fn span_of(&self, question: &Question, to: i64, zv: bool) -> Published {
        let from = self.display_of(question.shown.start);
        if !self.elements {
            return Published { first: 0, last: 0, from, end: question.shown.end - self.from };
        }
        self.marks.span(from, to, zv, self.text.utf8.len())
    }

    /// The elements PUBLISHED of this walk, kept past it.
    pub(super) fn elements_of(&self, published: Published) -> Elements {
        self.marks.elements_of(published)
    }

    /// How many elements of the question's text are newlines.
    pub(super) fn newlines(&self, question: &Question, to: i64, zv: bool) -> usize {
        if !self.elements { return 0; }
        let span = self.span_of(question, to, zv);
        self.marks.newlines_in(span.from, span.end)
    }
}

impl Vm {
    /// What converting WINDOW's rows reads now, showing the region as
    /// HIGHLIGHT says and ELEMENTS or not.
    pub(super) fn walk_key(&mut self, window: Value, highlight: &Highlight, elements: bool) -> Result<WalkKey> {
        let width = self.window_body_size(window)?.0;
        let mut shown = self.shown_key(window, width, 0)?;
        (shown.start, shown.geometry, shown.min_hscroll, shown.suspended) = (0, (0, width, 0, 0, 0), 0, false);
        let word_wrap = elements && self.window_line_wrap(window, shown.buffer)? == romacs_layout_input::LineWrap::Word;
        Ok(WalkKey { shown, word_wrap, highlight: highlight.clone(), elements, evals: self.display_state.mode_line_evals })
    }

    pub(super) fn screen_walk(&mut self, window: Value, question: &mut Question, elements: bool,
        highlight: &Highlight, key: Option<WalkKey>) -> Result<Option<Walk>> {
        let id = self.window(window)?.id;
        let kept = key.as_ref().and_then(|key| self.display_state.walks.remove(&id).filter(|walk| walk.key.as_ref() == Some(key)));
        let walk = if elements {
            if let Some(clipped) = self.truncated_octets(window, question, highlight)? {
                return Ok(Some(clipped));
            }
            self.convert_screen(window, question, highlight, kept)?
        } else {
            self.walk_over(window, question.shown.clone(), Input::Characters, highlight, kept)?
        };
        Ok(walk.map(|walk| Walk { key, ..walk }))
    }

    /// WINDOW's rows over buffer bytes SHOWN of BUFFER as one walk: kept
    /// when it holds them from SHOWN's start, converted past its
    /// end when it ends short at a row start, else converted from SHOWN's
    /// start. Convert INPUT as requested, returning none where
    /// GNU's iterator refuses them. The walk is the caller's to keep.
    fn walk_over(&mut self, window: Value, shown: std::ops::Range<usize>, input: Input, highlight: &Highlight, kept: Option<Walk>)
        -> Result<Option<Walk>> {
        let buffer = self.window(window)?.buffer;
        // Rows above the walk's, as a scroll measures them: converted, and
        // the walk added after them where they end at its start's row.
        let kept = match kept {
            Some(walk) if shown.start < walk.from && shown.end >= walk.from => {
                match self.convert_rows(window, shown.start..walk.from, input.complete(), highlight, &walk.table)? {
                    Some(mut above) if above.open => { above.extend(walk); Some(above) }
                    _ => None,
                }
            }
            kept => kept,
        };
        let walk = match kept {
            Some(walk) if walk.starts_row(shown.start) && walk.to >= shown.end => Some(walk),
            Some(mut walk) if walk.starts_row(shown.start) && walk.open => {
                let more = self.convert_rows(window, walk.to..shown.end, input, highlight, &walk.table)?;
                more.map(|more| { walk.extend(more); walk })
            }
            _ => {
                self.display_state.stats.texts += 1;
                let table = self.display_faces_for(window, buffer)?;
                self.convert_rows(window, shown, input, highlight, &table)?
            }
        };
        Ok(walk)
    }

    /// Convert just the ranges the layout host certified. Keep no
    /// contiguous Walk across the gaps. As with display elements the
    /// last segment maps the byte past the snapshot to its real end.
    pub(super) fn clipped_rows(&mut self, window: Value, question: &Question, ranges: Vec<std::ops::Range<usize>>) -> Result<ShownText> {
        let buffer = self.window(window)?.buffer;
        let table = self.display_faces_for(window, buffer)?;
        self.display_state.stats.texts += 1;
        let mut joined: Option<Walk> = None;
        for range in ranges {
            let mut part = self.convert_rows(window, range.clone(), Input::Characters, &Highlight::None, &table)?.ok_or("window text unconverted")?;
            part.segments.push(mini_window::Segment { display: 0, buffer: range.start, len: range.len(), string: false });
            if let Some(walk) = &mut joined { walk.extend(part); } else { joined = Some(part); }
        }
        let mut walk = joined.ok_or("empty row projection")?;
        let faces = window_faces(self.face_table(&table), self.terminal_binding_for_buffer(buffer));
        let len = walk.text.utf8.len();
        if question.at_zv && decorated(&faces.default) { walk.text.extends.push(Extend { byte: len, face: FaceHandle(0) }); }
        walk.segments.push(mini_window::Segment { display: len, buffer: question.shown.end, len: 1, string: false });
        let mut shown = ShownText {
            text: walk.text, start_byte: 0, point_byte: len, faces, base: 0, range: question.shown.clone(),
            at_zv: question.at_zv, table, merged: walk.merged.into_iter().collect(), segments: Some(walk.segments),
            stretches: vec![], images: vec![], indicators: vec![], wrap_flips: vec![], prefixes: vec![], strips: vec![], blocks: vec![], films: walk.films, marks: None, region: None,
        };
        if question.shown.contains(&question.point_byte) { shown.point_byte = shown.display_byte(question.point_byte); }
        Ok(shown)
    }

    /// Return whether redisplay retained this keyed walk for the next question.
    pub(super) fn keep_walk(&mut self, window: Value, walk: Walk) -> Result<bool> {
        let id = self.window(window)?.id;
        if walk.key.is_none() || !self.display_state.converting(id) {
            return Ok(false);
        }
        self.display_state.walks.insert(id, walk);
        Ok(true)
    }

    /// WINDOW's rows over buffer bytes SHOWN converted in TABLE's faces.
    /// The iterator can refuse elements or stop after a whole line.
    fn convert_rows(&mut self, window: Value, mut shown: std::ops::Range<usize>, input: Input, highlight: &Highlight, table: &TableRef) -> Result<Option<Walk>> {
        self.display_state.stats.text_bytes += shown.len() as u64;
        let buffer = self.window(window)?.buffer;
        let elements = match input {
            Input::Characters => None,
            Input::Elements(pixels) => {
                let Ok(b) = self.shown_text(buffer) else { return Err("Unicode display buffer required".into()) };
                let pos = |byte: usize| b.char_of_byte(ByteOffset(byte)).map(CharOffset::position);
                let (from, to) = (pos(shown.start)?, pos(shown.end)?);
                let font_width = self.default_cell(table)[1];
                match crate::prim::Leaf::new(self).window_shown_elements(window, from, to, pixels, font_width) {
                    Ok(elements) => {
                        if elements.end < to {
                            let end = CharOffset::from_position(elements.end).ok_or("invalid iterator end")?;
                            let end = self.shown_text(buffer)?.byte_of_char(end)?.0;
                            self.display_state.stats.text_bytes -= (shown.end - end) as u64;
                            shown.end = end;
                        }
                        Some(elements)
                    }
                    Err(fault) => return self.refused_rows(buffer, &shown, fault),
                }
            }
        };
        let region_face = self.known_symbol(crate::known::Known::Region);
        if elements.is_none() && self.shows_octets(buffer, &shown) {
            return Ok(None);
        }
        let mut sources = ElementFaces::new(self, window, buffer, shown.clone())?;
        match highlight {
            Highlight::None => {}
            Highlight::Laid => sources.lit = Some(region_face),
            Highlight::Merged(range) => sources.add_region(range.clone(), region_face),
        }
        let indicators = match &elements {
            Some(e) if !e.indicators.is_empty() => self.row_indicators(window, table, shown.end, &e.indicators, &mut sources.merged)?,
            _ => vec![],
        };
        let (mut walk, marks) = self.rows_in(buffer, table, shown, elements, highlight, sources)?;
        walk.indicators = indicators;
        walk.films = self.film_runs(buffer, marks, &walk.text.utf8)?;
        // Only the lists are kept (`note_read'): a named face is free.
        for &face in &walk.faces { self.note_read(Value(face)); }
        Ok(Some(walk))
    }

    /// Resolve side decorations while the iterator's Lisp values are live.
    fn row_indicators(&mut self, window: Value, table: &TableRef, end: usize,
                      specs: &[(usize, crate::fringe::Indicator)], merged: &mut HashMap<u64, FaceHandle>) -> Result<Vec<RowIndicator>> {
        use crate::fringe::Indicator;
        let w = self.window(window)?;
        let width = w.width as usize;
        let at_end = end == self.shown_text(w.buffer)?.accessible().end.0;
        let mut out = vec![];
        for &(byte, spec) in specs {
            if byte > end || (byte == end && !at_end) { break; }
            self.native_poll_text()?;
            let (right, indicator) = match spec {
                Indicator::Fringe { right, bitmap, face } => {
                    let handle = self.face_handle(self.face_table(table), merged, face);
                    let Ok(Some(bitmap)) = self.fringe_bitmap(bitmap, handle, table) else { continue };
                    (right, romacs_layout_input::Indicator::Fringe(bitmap))
                }
                Indicator::Margin { right, string } => {
                    let Some(text) = self.decoration_text(string, width, table, merged)? else { continue };
                    (right, romacs_layout_input::Indicator::Margin(text))
                }
            };
            out.push(RowIndicator { byte, right, indicator });
        }
        Ok(out)
    }

    /// The display iterator's FAULT: Ok where it only refused the text,
    /// which then shows as characters. A cancelled layout (`STOPPED`)
    /// always leaves the build so redisplay retries instead of falling back
    /// to plain characters. Under a question Lisp asked, a quit its poll
    /// took (C-g, `debug-on-event`) and an escape leave the question,
    /// behind [`crate::quit::ESCAPED`] (`Vm::rows_fault` raises them
    /// again); redisplay's polls quit nothing.
    pub(super) fn iterator_refused(&mut self, fault: &crate::prim::Fault) -> Result<()> {
        if matches!(fault, crate::prim::Fault::Error(error) if error == romacs_layout_input::cancel::STOPPED) {
            return Err(romacs_layout_input::cancel::STOPPED.into());
        }
        if !self.mutator.native_quit { return Ok(()); }
        match fault {
            crate::prim::Fault::Escape => {}
            crate::prim::Fault::Error(error) if error == crate::quit::ESCAPED => {}
            &crate::prim::Fault::Signal(condition, data) if condition == self.intern("quit") =>
                self.leave_escape(crate::threaded::Escape::Signal(condition, data)),
            _ => return Ok(()),
        }
        Err(crate::quit::ESCAPED.into())
    }

    /// BUFFER's bytes SHOWN in TABLE's faces from SOURCES: as ELEMENTS,
    /// else as its characters; and what of it is marked with a film.
    fn rows_in(&self, buffer: Value, table: &TableRef, shown: std::ops::Range<usize>, elements: Option<crate::prim::Elements>,
               highlight: &Highlight, mut sources: ElementFaces) -> Result<(Walk, films::Marks)> {
        let ft = self.face_table(table);
        let terminal = self.terminal_binding_for_buffer(buffer);
        let faces = window_faces(ft, terminal);
        let visible_styles = terminal.filter(|b| !b.styles.is_empty()).map_or_else(Vec::new, |b| b.styles.in_range(shown.clone()));
        let styles = visible_styles.as_slice();
        let Ok(b) = self.shown_text(buffer) else { return Err("Unicode display buffer required".into()) };
        let mut rows = Rows { vm: self, b, table, ft, highlight, painted: Painted::default(), styles, palette: terminal.map_or(&[], |binding| binding.palette.as_ref()), style_index: styles.partition_point(|run| run.bytes.end <= shown.start),
            ansi: if styles.is_empty() { crate::terminal::DEFAULT_ANSI } else { self.terminal_ansi() },
            region_background: self.named(ft, "region").map(|i| faces.get(ft, i).background),
            // A control character other than TAB and newline shows as an escape.
            escape: self.named(ft, "escape-glyph"), terminal_faces: HashMap::new(), region_faces: HashMap::new(), faces };
        let mut walk = match elements {
            None => rows.characters(shown, !matches!(highlight, Highlight::Merged(_)) && styles.is_empty(), &mut sources)?,
            Some(e) => {
                let mut walk = rows.elements(shown, &e.shown, (&e.images, &e.trees), &mut sources)?;
                let mut skipped = e.skipped_conditions;
                // The iterator can look past the last delivered element.
                if walk.to < b.accessible().end.0 {
                    skipped.truncate(skipped.partition_point(|run| run.start < walk.to));
                    if let Some(last) = skipped.last_mut() { last.end = last.end.min(walk.to); }
                }
                walk.marks.skipped_conditions = skipped;
                walk
            }
        };
        let (own, lit) = rows.painted.runs(highlight);
        own.put(&mut walk.text);
        walk.lit = lit;
        walk.faces = sources.layered.keys().flat_map(|layers| &layers.faces).map(|face| face.0).collect();
        walk.merged = sources.merged.into_iter().collect();
        Ok((walk, sources.marks))
    }

    /// The text QUESTION asks of WALK, a walk of WINDOW's rows through
    /// its end, in the form a snapshot publishes.
    pub(super) fn shown_from(&mut self, window: Value, walk: &Walk, question: Question) -> Result<ShownText> {
        let buffer = self.window(window)?.buffer;
        let table = walk.table.clone();
        let Ok(b) = self.shown_text(buffer) else { return Err("Unicode display buffer required".into()) };
        let to = b.char_of_byte(ByteOffset(question.shown.end))?.position();
        let published = walk.span_of(&question, to, question.shown.end >= b.accessible().end.0);
        let (from, end) = (published.from, published.end);
        let ft = self.face_table(&table);
        let terminal = self.terminal_binding_for_buffer(buffer);
        let faces = window_faces(ft, terminal);
        let pictures = terminal.filter(|t| t.pictures.showing(t.alternate) && t.text_revision == Some(b.edits_revision()));
        let mut text = TextSlice { utf8: walk.text.utf8[from..end].to_owned(), face_runs: vec![],
            raw: within(&walk.text.raw, from, end, |&r| r, |_, at| at), extends: vec![] };
        Runs::part((&walk.text.face_runs, &walk.text.extends), from..end).put(&mut text);
        let len = text.utf8.len();
        // The row ending at point-max extends the default face.
        if question.at_zv && decorated(&faces.default) { text.extends.push(Extend { byte: len, face: FaceHandle(0) }); }
        let region = walk.lit.as_ref().map(|lit| Region::new(&text, lit.within(from..end)));
        if !walk.elements {
            let base = question.shown.start;
            let images = pictures.map_or_else(Vec::new, |t| t.pictures.visible(t.alternate, question.shown.clone())
                .map(|i| InlineImage { byte: i.byte - base, ..i }).collect());
            let start_byte = question.start_byte.clamp(question.shown.start, question.shown.end) - base;
            // Point outside the published bytes is not shown: no glyph is at it.
            let point_byte = question.point_byte.checked_sub(base).filter(|&p| p <= len).unwrap_or(len);
            return Ok(ShownText { text, start_byte, point_byte, faces, base, range: question.shown, at_zv: question.at_zv, table: table.clone(), merged: walk.merged.iter().copied().collect(),
                segments: None, stretches: vec![], images, indicators: vec![], wrap_flips: vec![], prefixes: vec![], strips: vec![], blocks: vec![], films: films::within(&walk.films, from, end), marks: None, region });
        }
        let start_byte = walk.marks.start_byte(published, question.start);
        let point_byte = walk.marks.point_byte(published, question.point);
        let mut segments = segments_in(&walk.segments, from, end);
        let mut images = within(&walk.images, from, end, |i| i.byte, |i, at| InlineImage { byte: at, ..i });
        if let Some(binding) = pictures { place_terminal_images(binding, &segments, &mut images); }
        // Past the last element: the end of the text published.
        segments.push(mini_window::Segment { display: len, buffer: question.shown.end, len: 1, string: false });
        let mut stretches = within(&walk.stretches, from, end, |s| s.byte, |s, at| Stretch { byte: at, ..s });
        let relative: Vec<_> = within(&walk.relative, from, end, |r| r.display, |r, at| Relative { display: at, ..r }).into_iter().map(|r| (r.display, r.face, r.c, r.factor)).collect();
        let wrap_flips = within(&walk.wrap_flips, from, end, |&w| w, |_, at| at);
        if !relative.is_empty() {
            let published = faces.published(ft);
            self.relative_stretches(relative, published, &mut stretches)?;
        }
        let indicators = walk.indicators.iter().filter(|i| question.shown.contains(&i.byte) || (question.at_zv && i.byte == question.shown.end))
            .map(|i| RowIndicator { byte: super::shown_text::display_at(Some(&segments), 0, len, i.byte), ..i.clone() }).collect();
        Ok(ShownText { text, start_byte, point_byte, faces, base: 0, range: question.shown, at_zv: question.at_zv, table, merged: walk.merged.iter().copied().collect(),
            segments: Some(segments), stretches, images, indicators, wrap_flips, prefixes: vec![], strips: vec![], blocks: vec![], films: films::within(&walk.films, from, end), marks: walk.key.is_some().then_some(published), region })
    }
}

/// Buffer segments and display strings occupy disjoint bytes. Only the
/// former can still show a terminal cell, in their original order.
fn place_terminal_images(binding: &TerminalBinding, segments: &[mini_window::Segment], images: &mut Vec<InlineImage>) {
    let merge = !images.is_empty();
    for segment in segments.iter().filter(|s| !s.string) {
        let cells = binding.pictures.visible(binding.alternate, segment.buffer..segment.buffer + segment.len);
        images.extend(cells.map(|i| InlineImage { byte: segment.display + (i.byte - segment.buffer), ..i }));
    }
    if merge { images.sort_unstable_by_key(|i| i.byte); }
}

/// How many of BYTES, from their start, show as themselves in one face:
/// printable ASCII and TABs, and newlines when NEWLINES. Whole blocks are
/// checked branch-free, so that a long line's scan vectorizes.
#[expect(clippy::needless_bitwise_bool, reason = "a lazy `||` branches per byte and keeps the scan from vectorizing")]
fn plain_prefix(bytes: &[u8], newlines: bool) -> usize {
    const BLOCK: usize = 64;
    let odd = |c: u8| ((c < 0x20) & (c != b'\t') & ((c != b'\n') | !newlines)) | (c >= 0x7f);
    let mut at = 0;
    while at + BLOCK <= bytes.len() && !bytes[at..at + BLOCK].iter().fold(false, |any, &c| any | odd(c)) { at += BLOCK; }
    at + bytes[at..].iter().position(|&c| odd(c)).unwrap_or(bytes.len() - at)
}

/// What converting a walk's rows reads: the VM, the buffer's text, the
/// window's face table and faces, how it shows the region, the styles
/// of a terminal it shows (the next one's index) and their faces, and the
/// faces made for the escape glyph and for the region over a style; and
/// what it painted its text in.
struct Rows<'v> {
    vm: &'v Vm,
    b: &'v crate::annotations::AnnotatedBuffer,
    table: &'v TableRef,
    ft: &'v FaceTable,
    faces: WindowFaces,
    highlight: &'v Highlight,
    painted: Painted,
    styles: &'v [crate::terminal::TerminalStyleRun],
    style_index: usize,
    palette: &'v [(u16, [u8; 3])],
    ansi: [[u8; 3]; 16],
    region_background: Option<[u8; 3]>,
    escape: Option<FaceHandle>,
    terminal_faces: HashMap<crate::terminal::TerminalStyle, FaceHandle>,
    region_faces: HashMap<u32, FaceHandle>,
}

impl Rows<'_> {
    /// The face the buffer's character CH at byte AT shows in, and for a
    /// newline the face its row paints past the text in (`extend_face`).
    fn buffer_face(&mut self, sources: &mut ElementFaces, at: usize, ch: char) -> Result<(Faced, Faced<Option<FaceHandle>>)> {
        let ft = self.ft;
        // Within the last run of one face, that face.
        let mut face = if (sources.run.0..sources.run.1).contains(&at) { sources.run.2 }
            else { self.vm.element_face(ft, sources, crate::prim::FaceKey::Buffer, at)? };
        // Whether the faces merged at AT (`sources.run') alone make its face.
        let mut layered = true;
        if ((ch.is_control() && ch != '\n' && ch != '\t') || self.b.is_raw_at(at)) && let Some(escape) = self.escape { face = Faced::both(escape); layered = false; }
        while self.styles.get(self.style_index).is_some_and(|run| run.bytes.end <= at) { self.style_index += 1; }
        if let Some(run) = self.styles.get(self.style_index).filter(|run| run.bytes.contains(&at)) {
            layered = false;
            let (default, ansi) = (&self.faces.default, &self.ansi);
            face = Faced::both(*self.terminal_faces.entry(run.style).or_insert_with(|| {
                let resolved = run.style.with_palette(self.palette).face(default, ansi);
                if resolved == *default { return FaceHandle(0); }
                ft.add(resolved)
            }));
        }
        if !layered { face = self.lent(face.own, at); }
        // xdisp.c extend_face_to_end_of_line: a newline in the default
        // face extends the default, which paints only lines; any other
        // the filtered merge of the faces there.
        if ch != '\n' { return Ok((face, Faced::both(None))); }
        let plain = Faced::both(FaceHandle(0));
        let merged = if layered && face != plain { self.vm.extend_faces(ft, sources) } else { Faced::both(None) };
        let extend = |face, merged| if face == plain.own { decorated(&self.faces.default).then_some(face) } else { merged };
        Ok((face, Faced { own: extend(face.own, merged.own), lit: extend(face.lit, merged.lit) }))
    }

    /// FACE as the character at byte AT shows in it. The region is one of
    /// the overlays, merged at its priority (`ElementFaces::add_region`,
    /// `ElementFaces::lit`); where an escape or a terminal's style makes
    /// the face instead, it lends its background.
    fn lent(&mut self, face: FaceHandle, at: usize) -> Faced {
        let (own, lit) = match self.highlight {
            Highlight::None => (false, false),
            Highlight::Laid => (false, true),
            Highlight::Merged(range) => (range.contains(&at), range.contains(&at)),
        };
        let Some(background) = self.region_background.filter(|_| lit) else { return Faced::both(face) };
        let (ft, faces) = (self.ft, &self.faces);
        let selected = *self.region_faces.entry(face.0).or_insert_with(|| {
            let mut selected = faces.get(ft, face);
            selected.background = background;
            ft.add(selected)
        });
        Faced { own: if own { selected } else { face }, lit: selected }
    }

    /// The buffer's characters SHOWN, each in its face (`BUFFER_FACE`).
    /// PLAIN, no region merged and no terminal style: a face holds through its
    /// property run but on an escaped control character.
    fn characters(&mut self, shown: std::ops::Range<usize>, plain: bool, sources: &mut ElementFaces) -> Result<Walk> {
        let (b, base) = (self.b, shown.start);
        // The raw bytes shown, as offsets into the published text; an
        // element path publishes a raw byte as its escape's characters.
        let (utf8, raw) = b.shown_slice(ByteOffset(shown.start)..ByteOffset(shown.end))?;
        let utf8 = utf8.into_owned();
        let mut rows: Vec<(usize, usize)> = vec![];
        let default = Faced::both(FaceHandle(0));
        let mut run = (base, default);
        let default_lines = decorated(&self.faces.default);
        let bytes = utf8.as_bytes();
        let mut offset = 0;
        while offset < bytes.len() {
            let at = base + offset;
            // Within a face's run, the printable ASCII characters, tabs and
            // newlines it shows as itself go at once in the run's face.
            if plain && at < run.0 {
                let newlines = run.1 == default && !default_lines;
                let limit = (run.0 - base).min(bytes.len());
                let stop = offset + plain_prefix(&bytes[offset..limit], newlines);
                if stop > offset {
                    self.painted.show(offset..stop, run.1);
                    sources.shows(offset..stop, at);
                    if newlines {
                        rows.extend(memchr::memchr_iter(b'\n', &bytes[offset..stop]).map(|i| (offset + i + 1, base + offset + i + 1)));
                    }
                    offset = stop;
                    continue;
                }
            }
            let Some(ch) = utf8[offset..].chars().next() else { break };
            let escaped = (ch.is_control() && ch != '\n' && ch != '\t') || b.is_raw_at(at);
            let face = if plain && at < run.0 && !escaped && (ch != '\n' || (run.1 == default && !default_lines)) { run.1 } else {
                let (face, extend) = self.buffer_face(sources, at, ch)?;
                self.painted.end(offset, extend);
                if plain && !escaped { run = (sources.run.1, face); }
                face
            };
            let end = offset + ch.len_utf8();
            self.painted.show(offset..end, face);
            sources.shows(offset..end, at);
            if ch == '\n' { rows.push((end, base + end)); }
            offset = end;
        }
        let open = utf8.ends_with('\n');
        Ok(Walk { key: None, table: self.table.clone(), elements: false, from: shown.start, to: shown.end, open, text: TextSlice { utf8, face_runs: vec![], raw, extends: vec![] }, lit: None,
            segments: vec![], stretches: vec![], images: vec![], indicators: vec![], wrap_flips: vec![], films: vec![], relative: vec![], marks: Marks::default(), rows, merged: vec![], faces: vec![] })
    }

    /// ELEMENTS, the display elements of the buffer's bytes SHOWN with the
    /// images and trees PLACED shows, each in its face: each element's character, its
    /// face, and the buffer byte it shows, its own for the buffer's
    /// character, its position's for the rest; and its relative spaces.
    fn elements(&mut self, shown: std::ops::Range<usize>, elements: &[crate::prim::Shown], placed: (&[InlineImage], &[Stretch]), sources: &mut ElementFaces) -> Result<Walk> {
        let mut walk = Walk { key: None, table: self.table.clone(), elements: true, from: shown.start, to: shown.end, open: false,
            text: TextSlice { utf8: String::new(), face_runs: vec![], raw: vec![], extends: vec![] }, lit: None,
            segments: vec![], stretches: vec![], images: vec![], indicators: vec![], wrap_flips: vec![], films: vec![], relative: vec![], marks: Marks::default(), rows: vec![], merged: vec![], faces: vec![] };
        for e in elements {
            if let crate::prim::ShownKind::Run { byte, len } = e.kind {
                self.run(&mut walk, e.charpos, byte..byte + len, sources)?;
                continue;
            }
            let at = self.b.byte_of_char(CharOffset::from_position(e.charpos.max(1)).ok_or("index out of range")?)?.0;
            let own = e.kind == crate::prim::ShownKind::Buffer;
            self.element(&mut walk, e, at, placed, sources)?;
            if own && e.c == '\n' {
                walk.rows.push((walk.text.utf8.len(), at + 1));
            }
        }
        // A walk that ends after a newline shown as itself ends at a row start.
        walk.open = walk.rows.last() == Some(&(walk.text.utf8.len(), shown.end));
        Ok(walk)
    }

    /// Add to WALK the buffer's characters at BYTES from position CHARPOS,
    /// each an element that shows as itself (`ShownKind::Run`), as one
    /// element each would add.
    fn run(&mut self, walk: &mut Walk, charpos: i64, bytes: std::ops::Range<usize>, sources: &mut ElementFaces) -> Result<()> {
        let text = self.b.slice(ByteOffset(bytes.start)..ByteOffset(bytes.end))?;
        let raw = text.as_bytes();
        if raw.is_empty() { return Ok(()); }
        let base_display = walk.text.utf8.len();
        walk.text.utf8.push_str(&text);
        match walk.segments.last_mut() {
            Some(s) if !s.string && s.buffer + s.len == bytes.start && s.display + s.len == base_display => s.len += raw.len(),
            _ => walk.segments.push(mini_window::Segment { display: base_display, buffer: bytes.start, len: raw.len(), string: false }),
        }
        walk.marks.push_run(base_display, charpos, raw.len());
        for nl in memchr::memchr_iter(b'\n', raw) {
            walk.marks.push_newline(base_display + nl);
            walk.rows.push((base_display + nl + 1, bytes.start + nl + 1));
        }
        if matches!(self.highlight, Highlight::Merged(_)) || !self.styles.is_empty() {
            self.paint_styled_run(base_display, bytes.start, raw, sources)
        } else {
            self.paint_plain_run(base_display, bytes.start, raw, sources)
        }
    }

    /// Paint a plain ASCII run in bulk by `ElementFaces` face runs.
    fn paint_plain_run(&mut self, base_display: usize, base_buffer: usize, raw: &[u8], sources: &mut ElementFaces) -> Result<()> {
        let default = Faced::both(FaceHandle(0));
        let default_lines = decorated(&self.faces.default);
        let mut offset = 0;
        while offset < raw.len() {
            let at = base_buffer + offset;
            let face = if (sources.run.0..sources.run.1).contains(&at) {
                sources.run.2
            } else {
                self.vm.element_face(self.ft, sources, crate::prim::FaceKey::Buffer, at)?
            };
            let end = sources.run.1.saturating_sub(base_buffer).min(raw.len()).max(offset + 1);
            let display = base_display + offset;
            self.painted.show(display..base_display + end, face);
            sources.shows(display..base_display + end, at);
            if face != default || default_lines {
                self.extend_run_newlines(display, &raw[offset..end], face, default_lines, sources);
            }
            offset = end;
        }
        Ok(())
    }

    /// Record line-end extensions for newlines inside one face run.
    fn extend_run_newlines(&mut self, display: usize, chunk: &[u8], face: Faced, default_lines: bool, sources: &mut ElementFaces) {
        let mut nls = memchr::memchr_iter(b'\n', chunk);
        let Some(first) = nls.next() else { return };
        let merged = if face == Faced::both(FaceHandle(0)) {
            Faced::both(None)
        } else {
            self.vm.extend_faces(self.ft, sources)
        };
        let ext = |f, m| if f == FaceHandle(0) { default_lines.then_some(f) } else { m };
        let extend = Faced { own: ext(face.own, merged.own), lit: ext(face.lit, merged.lit) };
        self.painted.end(display + first, extend);
        for nl in nls {
            self.painted.end(display + nl, extend);
        }
    }

    /// Paint a plain ASCII run per byte when merged region highlights or
    /// terminal styles can vary within a property run.
    fn paint_styled_run(&mut self, base_display: usize, base_buffer: usize, raw: &[u8], sources: &mut ElementFaces) -> Result<()> {
        for (offset, &byte) in raw.iter().enumerate() {
            let at = base_buffer + offset;
            let display = base_display + offset;
            let (face, extend) = self.buffer_face(sources, at, char::from(byte))?;
            self.painted.end(display, extend);
            self.painted.show(display..display + 1, face);
            sources.shows(display..display + 1, at);
        }
        Ok(())
    }

    /// Add element E, at buffer byte AT, to WALK.
    fn element(&mut self, walk: &mut Walk, e: &crate::prim::Shown, at: usize, (images, trees): (&[InlineImage], &[Stretch]), sources: &mut ElementFaces) -> Result<()> {
        let display = walk.text.utf8.len();
        let own = e.kind == crate::prim::ShownKind::Buffer;
        let face = if own {
            let (face, extend) = self.buffer_face(sources, at, e.c)?;
            self.painted.end(display, extend);
            face
        } else {
            let face = self.vm.element_face(self.ft, sources, e.face, at)?;
            // A string's newline extends the string's face itself
            // (extend_face_to_end_of_line's `it->s').
            if e.c == '\n' {
                let extend = |face| (face != FaceHandle(0) || decorated(&self.faces.default)).then_some(face);
                self.painted.end(display, Faced { own: extend(face.own), lit: extend(face.lit) });
            }
            if e.c.is_control() && e.c != '\n' && e.c != '\t' && let Some(escape) = self.escape { Faced::both(escape) } else { face }
        };
        if let crate::prim::ShownKind::Stretch(width) = e.kind { walk.stretches.push(Stretch { byte: display, width, tree: None, rule: None }); }
        if let crate::prim::ShownKind::Tree(k) = e.kind { walk.stretches.push(Stretch { byte: display, ..trees[k] }); }
        if let crate::prim::ShownKind::Image(k) = e.kind { walk.images.push(InlineImage { byte: display, ..images[k] }); }
        // A relative space's width waits for the host's glyph of C.
        let shown = if let crate::prim::ShownKind::Relative { factor, c } = e.kind {
            walk.relative.push(Relative { display, face: face.own, c, factor });
            ' '
        } else { e.c };
        walk.text.utf8.push(shown);
        self.painted.show(display..walk.text.utf8.len(), face);
        if e.whitespace != matches!(shown, ' ' | '\t') { walk.wrap_flips.push(display); }
        let len = walk.text.utf8.len() - display;
        if own { sources.shows(display..display + len, at); }
        match walk.segments.last_mut() {
            Some(s) if !s.string && own && s.buffer + s.len == at && s.display + s.len == display => s.len += len,
            Some(s) if s.string && !own && s.buffer == at && s.display + s.len == display => s.len += len,
            _ => walk.segments.push(mini_window::Segment { display, buffer: at, len, string: !own }),
        }
        let cursor = matches!(e.kind, crate::prim::ShownKind::Other { cursor: true, .. });
        let flags = (u8::from(own) * OWN) | (u8::from(e.replaces) * REPLACES) | (u8::from(cursor) * CURSOR);
        walk.marks.push_element(display, e.charpos, flags, e.c == '\n');
        Ok(())
    }
}

#[cfg(test)]
mod tests;
