//! The mini-window's display (xdisp.c): its buffer's text with the overlay
//! strings the display iterator delivers at each position
//! (`load_overlay_strings`), and the height that display takes
//! (`resize_mini_window`). Completion UIs such as icomplete show their
//! candidates this way. Other windows do not show overlay strings yet:
//! their point visibility and scrolling (window/redisplay.rs) count buffer lines,
//! not display lines.
use crate::{data::Object, overlay_order::OverlayEntry, Result, Value, Vm, coordinates, overlay_order};
use crate::width_rule::WidthRule;
use romacs_layout_input::{FaceRun, LineWrap};
use std::fmt::Write as _;
use std::ops::Range;

/// A run of display text: `len` bytes of buffer text from buffer byte
/// `buffer`, or, when `string`, an overlay string shown at buffer byte `buffer`.
#[derive(Clone, Copy, Debug, PartialEq, romacs_snapshot::Snapshot)]
pub(crate) struct Segment {
    pub display: usize,
    pub buffer: usize,
    pub len: usize,
    pub string: bool,
}

/// A buffer's text with its overlay strings spliced in.
#[derive(Default)]
pub(super) struct Spliced {
    pub text: String,
    /// Display byte and specification of each explicit space in an overlay.
    pub spaces: Vec<(usize, Value)>,
    /// The `face` property of each run of string text, in display bytes.
    pub string_faces: Vec<(Range<usize>, Value)>,
    pub segments: Vec<Segment>,
    /// (buffer byte, display byte): the first string character shown at
    /// that buffer byte whose `cursor` property is non-nil.
    pub cursors: Vec<(usize, usize)>,
}

/// Keep whole rows starting at the end for ad hoc scrolling, otherwise
/// at the beginning. A single oversized row gets the available room.
fn fit_rows(rows: &[romacs_layout_input::Row], cell: u32, most: u32, tail: bool) -> (u32, Option<usize>) {
    let mut height = 0u32;
    for n in 0..rows.len() {
        let i = if tail { rows.len() - 1 - n } else { n };
        let pixels = romacs_display_protocol::px::extent(rows[i].height.ceil()).max(cell);
        if height > 0 && pixels > most.saturating_sub(height) {
            return (height, tail.then(|| rows[i + 1].start));
        }
        height += pixels.min(most);
    }
    (height.max(cell.min(most)), None)
}

impl Spliced {
    fn needs_layout(&self) -> bool {
        !self.spaces.is_empty() || !self.text.is_ascii() || self.text.contains('\n')
    }

    pub fn has_strings(&self) -> bool {
        self.segments.iter().any(|s| s.string)
    }
    /// Where BUFFER's text shows, after the strings at BUFFER.
    pub fn after_strings(&self, buffer: usize) -> usize {
        display_of(&self.segments, buffer, self.text.len())
    }
    /// Where point at BUFFER shows: on a string character there that asks
    /// for the cursor, else after the strings (`set_cursor_from_row`).
    pub fn cursor(&self, buffer: usize) -> usize {
        self.cursors
            .binary_search_by_key(&buffer, |&(b, _)| b)
            .map_or_else(|_| self.after_strings(buffer), |idx| self.cursors[idx].1)
    }
    /// Where a display starting at BUFFER begins: before the strings there.
    pub fn before_strings(&self, buffer: usize) -> usize {
        let idx = self.segments.partition_point(|s| s.buffer < buffer);
        match self.segments.get(idx) {
            Some(s) if s.string && s.buffer == buffer => s.display,
            _ => self.after_strings(buffer),
        }
    }
}

/// The display byte of BUFFER's own text in SEGMENTS (END past the text).
fn display_of(segments: &[Segment], buffer: usize, end: usize) -> usize {
    let idx = segments.partition_point(|s| {
        let seg_end = if s.string { s.buffer } else { s.buffer + s.len };
        seg_end <= buffer
    });
    match segments.get(idx) {
        Some(s) if !s.string && s.buffer <= buffer => s.display + (buffer - s.buffer),
        _ => end,
    }
}

/// The buffer byte shown at display byte DISPLAY: a string's own position
/// for its characters, `BUFFER_END` past the text.
pub(crate) fn buffer_of(segments: &[Segment], display: usize, buffer_end: usize) -> usize {
    let idx = segments.partition_point(|s| s.display + s.len <= display);
    match segments.get(idx) {
        Some(s) if s.display <= display => {
            if s.string { s.buffer } else { s.buffer + (display - s.display) }
        }
        _ => buffer_end,
    }
}

/// The buffer byte a window showing SEGMENTS ends at, its layout ending at
/// display byte DISPLAY: the end of its last row showing text (GNU's
/// `window_end_pos`, from `try_window`'s `last_text_row`). A display that runs
/// past the last element (`Vm::window_text` closes SEGMENTS with the end of
/// the text published) ends there, but for text hidden from just after a
/// shown newline: the empty row left for it shows no text, so the row
/// before it ends the window. NEWLINE says whether a buffer byte is one.
pub(crate) fn shown_end(segments: &[Segment], display: usize, buffer_end: usize, newline: impl Fn(usize) -> bool) -> usize {
    let end = buffer_of(segments, display, buffer_end);
    match segments {
        [.., last, past] if display >= past.display && !last.string && last.len > 0 => {
            let hidden = last.buffer + last.len;
            if hidden < past.buffer && newline(hidden - 1) { hidden } else { end }
        }
        _ => end,
    }
}

fn push_merged_run(merged: &mut Vec<FaceRun>, run: FaceRun) {
    match merged.last_mut() {
        Some(last) if last.face == run.face && last.bytes.end == run.bytes.start => {
            last.bytes.end = run.bytes.end;
        }
        _ => merged.push(run),
    }
}

fn runs_disjoint_sorted(runs: &[FaceRun]) -> bool {
    runs.iter().all(|r| r.bytes.start <= r.bytes.end)
        && runs.windows(2).all(|w| w[0].bytes.end <= w[1].bytes.start)
}

fn buf_segments_sorted(segments: &[Segment]) -> bool {
    let mut prev: Option<(usize, usize)> = None;
    for s in segments.iter().filter(|s| !s.string) {
        if let Some((buf_end, disp_end)) = prev
            && (s.buffer < buf_end || s.display < disp_end)
        {
            return false;
        }
        prev = Some((s.buffer + s.len, s.display + s.len));
    }
    true
}

fn sweep_buffer_runs(runs: &[FaceRun], segments: &[Segment]) -> Vec<FaceRun> {
    let mut moved = Vec::new();
    let mut r_idx = 0;
    for s in segments.iter().filter(|s| !s.string) {
        let end = s.buffer + s.len;
        while r_idx < runs.len() && runs[r_idx].bytes.end <= s.buffer {
            r_idx += 1;
        }
        let mut j = r_idx;
        while j < runs.len() && runs[j].bytes.start < end {
            let run = &runs[j];
            if s.buffer < run.bytes.end {
                let (from, to) = (run.bytes.start.max(s.buffer), run.bytes.end.min(end));
                moved.push(FaceRun {
                    bytes: s.display + (from - s.buffer)..s.display + (to - s.buffer),
                    face: run.face,
                });
            }
            if run.bytes.end <= end {
                r_idx = j + 1;
            }
            j += 1;
        }
    }
    moved
}

fn merge_sorted_runs(strings: Vec<FaceRun>, buf_runs: Vec<FaceRun>) -> Vec<FaceRun> {
    let mut merged = Vec::with_capacity(strings.len() + buf_runs.len());
    let mut a = strings.into_iter().peekable();
    let mut b = buf_runs.into_iter().peekable();
    while let (Some(sa), Some(sb)) = (a.peek(), b.peek()) {
        let next = if sa.bytes.start <= sb.bytes.start { a.next() } else { b.next() };
        if let Some(run) = next {
            push_merged_run(&mut merged, run);
        }
    }
    for run in a.chain(b) {
        push_merged_run(&mut merged, run);
    }
    merged
}

/// The display's face runs: RUNS over buffer bytes moved to where SEGMENTS
/// show that text, and STRINGS, already in display bytes, between them.
pub(super) fn display_face_runs(runs: &[FaceRun], segments: &[Segment], mut strings: Vec<FaceRun>) -> Vec<FaceRun> {
    if runs_disjoint_sorted(runs) && buf_segments_sorted(segments) {
        if !strings.is_sorted_by_key(|r| r.bytes.start) {
            strings.sort_by_key(|r| r.bytes.start);
        }
        let buf_runs = sweep_buffer_runs(runs, segments);
        return merge_sorted_runs(strings, buf_runs);
    }
    let mut out = strings;
    for s in segments.iter().filter(|s| !s.string) {
        let end = s.buffer + s.len;
        for run in runs.iter().filter(|r| r.bytes.start < end && s.buffer < r.bytes.end) {
            let (from, to) = (run.bytes.start.max(s.buffer), run.bytes.end.min(end));
            out.push(FaceRun { bytes: s.display + (from - s.buffer)..s.display + (to - s.buffer), face: run.face });
        }
    }
    out.sort_by_key(|r| r.bytes.start);
    let mut merged = Vec::with_capacity(out.len());
    for run in out {
        push_merged_run(&mut merged, run);
    }
    merged
}

/// Where each display row of TEXT starts, a byte offset: every text line
/// starts one, and unless WRAP truncates, a glyph that does not fit in
/// what is left of a row of WIDTH columns starts the next, or under
/// `word-wrap` the row's last wrap point (the first glyph after spaces or
/// TABs) does, as GNU's word wrap and romacs-layout break it. A TAB goes
/// to the next stop of `TAB_WIDTH` columns from its line's start, counting
/// the rows before it (`continuation_lines_width`; a TAB that does not fit
/// counts its row as full); any other character its width by RULE
/// (`width_rule.rs`).
fn row_starts(text: &str, width: usize, wrap: LineWrap, rule: &WidthRule) -> Vec<usize> {
    let advance = |c: char, line_x: usize| rule.columns(c as u32, line_x);
    let mut starts = vec![0];
    // AT is the row's x, CONTINUED the line's rows before it; WRAP_AT the
    // row's last wrap point and its x.
    let (mut at, mut continued, mut space, mut wrap_at) = (0, 0, false, None::<(usize, usize)>);
    for (byte, c) in text.char_indices() {
        if c == '\n' {
            starts.push(byte + 1);
            (at, continued, space, wrap_at) = (0, 0, false, None);
            continue;
        }
        let white = c == ' ' || c == '\t';
        if wrap == LineWrap::Word && space && !white { wrap_at = Some((byte, at)); }
        space = white;
        let mut glyph = advance(c, at + continued);
        while wrap != LineWrap::Truncate && at > 0 && at + glyph > width {
            if let Some((start, x)) = wrap_at.take().filter(|&(_, x)| x > 0) {
                // The row's glyphs from its wrap point keep their line x.
                starts.push(start);
                at -= x;
                continued += x;
            } else {
                starts.push(byte);
                continued += if c == '\t' { width } else { at };
                at = 0;
            }
            glyph = advance(c, at + continued);
        }
        at += glyph;
    }
    starts
}

/// Leave tabs for row measurement and layout, which know the widths
/// of the preceding glyphs. Show other controls as ^X and raw bytes as \OOO.
fn displayed(c: u32, out: &mut String) {
    match c {
        0x0a => out.push('\n'),
        0x09 => out.push('\t'),
        0x00..=0x1f | 0x7f => { out.push('^'); out.push(char::from((c ^ 0x40).to_le_bytes()[0])); }
        0x3f_ff_80..=0x3f_ff_ff => { let _ = write!(out, "\\{:o}", c - 0x3f_ff_00); }
        _ => out.push(char::from_u32(c).unwrap_or('\u{fffd}')),
    }
}

fn push_displayed_chunk(chunk: &[u8], multibyte: bool, out: &mut String) {
    if super::shown_text::plain_bytes(chunk)
        && let Ok(s) = std::str::from_utf8(chunk)
    {
        out.push_str(s);
        return;
    }
    for c in crate::lstring::chars_of(chunk, multibyte) {
        displayed(c, out);
    }
}

struct SpliceCtx {
    at: usize,
    face: Value,
    cursor: Value,
    has_cursor: bool,
}

impl Vm {
    /// BUFFER's TEXT as WINDOW displays it, with the before- and
    /// after-strings of the overlays that apply to WINDOW.
    pub(super) fn splice_overlay_strings(&mut self, window: Value, buffer: Value, text: &str) -> Result<Spliced> {
        let groups: Vec<(usize, Vec<Value>)> = self
            .overlay_strings(window, buffer)?
            .into_iter()
            .filter(|(at, _)| *at <= text.len())
            .collect();
        let mut out = Spliced::default();
        let extra: usize = groups
            .iter()
            .flat_map(|(_, strings)| strings.iter())
            .filter_map(|&s| self.str_view(s))
            .map(|v| v.bytes().len())
            .sum();
        let _ = out.text.try_reserve(text.len().saturating_add(extra));
        let face = self.known_symbol(crate::known::Known::Face);
        let cursor = self.known_symbol(crate::known::Known::Cursor);
        let mut copied = 0;
        for (at, strings) in groups {
            if at > copied {
                out.segments.push(Segment { display: out.text.len(), buffer: copied, len: at - copied, string: false });
                out.text.push_str(&text[copied..at]);
            }
            copied = at;
            for string in strings {
                let start = out.text.len();
                self.note_string(string);
                self.splice_string(string, at, face, cursor, &mut out)?;
                out.segments.push(Segment { display: start, buffer: at, len: out.text.len() - start, string: true });
            }
        }
        if text.len() > copied {
            out.segments.push(Segment { display: out.text.len(), buffer: copied, len: text.len() - copied, string: false });
            out.text.push_str(&text[copied..]);
        }
        Ok(out)
    }

    fn splice_run(
        &self,
        chunk: &[u8],
        multibyte: bool,
        set: Option<&romacs_store::PropSet<crate::store_val::StoreVal>>,
        ctx: &mut SpliceCtx,
        out: &mut Spliced,
    ) -> Result<()> {
        if chunk.is_empty() {
            return Ok(());
        }
        let plist = crate::annotations::Place::store(set, &self.store_pool);
        let value = self.annotation_resolve(&plist, ctx.face)?;
        let start = out.text.len();
        push_displayed_chunk(chunk, multibyte, &mut out.text);
        let end = out.text.len();
        if chunk == b" " && set.is_some() {
            let display = self.annotation_resolve(&plist, crate::properties::Key::DISPLAY.symbol())?;
            if display != Value::NIL { out.spaces.push((start, display)); }
        }
        match out.string_faces.last_mut() {
            Some((run, last)) if run.end == start && *last == value => run.end = end,
            _ => out.string_faces.push((start..end, value)),
        }
        if !ctx.has_cursor && self.annotation_resolve(&plist, ctx.cursor)? != Value::NIL {
            out.cursors.push((ctx.at, start));
            ctx.has_cursor = true;
        }
        Ok(())
    }

    fn splice_string(&self, string: Value, at: usize, face: Value, cursor: Value, out: &mut Spliced) -> Result<()> {
        let mut ctx = SpliceCtx {
            at,
            face,
            cursor,
            has_cursor: out.cursors.last().is_some_and(|&(b, _)| b == at),
        };
        let (aliases, defaults) = self.textget_variables();
        let no_globals = aliases == Value::NIL && defaults == Value::NIL;
        match self.object_if(string) {
            Some(Object::String(s) | Object::RawString(s)) => {
                let view = s.view();
                if view.bytes.is_empty() {
                    return Ok(());
                }
                let runs = s.properties.runs();
                if runs.is_empty() {
                    return self.splice_run(view.bytes, view.multibyte, None, &mut ctx, out);
                }
                if !ctx.has_cursor
                    && no_globals
                    && !s.properties.has_key(crate::properties::Key::CATEGORY)
                    && crate::properties::Key::of(cursor).is_some_and(|k| !s.properties.has_key(k))
                {
                    ctx.has_cursor = true;
                }
                let mut offset = 0;
                for (len, set) in runs.runs() {
                    let stop = (offset + len).min(view.bytes.len());
                    self.splice_run(&view.bytes[offset..stop], view.multibyte, Some(set), &mut ctx, out)?;
                    offset = stop;
                    if offset >= view.bytes.len() {
                        break;
                    }
                }
                if offset < view.bytes.len() {
                    self.splice_run(&view.bytes[offset..], view.multibyte, None, &mut ctx, out)?;
                }
                Ok(())
            }
            Some(Object::Bytes(bytes)) => self.splice_run(bytes, false, None, &mut ctx, out),
            _ => Err("overlay string required".into()),
        }
    }

    /// Each buffer byte where overlay strings show in WINDOW, in order,
    /// with its strings in `load_overlay_strings`' order: the after-strings
    /// of overlays ending there and the before-strings of those starting there.
    fn overlay_strings(&mut self, window: Value, buffer: Value) -> Result<Vec<(usize, Vec<Value>)>> {
        let (before, after, priority) =
            (self.known_symbol(crate::known::Known::BeforeString), self.known_symbol(crate::known::Known::AfterString), self.known_symbol(crate::known::Known::Priority));
        let Ok(b) = self.shown_text(buffer) else { return Err("text buffer required".into()) };
        let end = b.len_bytes();
        let mut overlays = vec![];
        self.visit_overlays_in(buffer, coordinates::ByteOffset(0)..coordinates::ByteOffset(end), |overlay, span| overlays.push((overlay, span)))?;
        let mut shown = vec![];
        for (overlay, span) in overlays {
            if !self.overlay_applies_to(overlay, window) { continue; }
            let (start, end) = (span.start.0, span.end.0);
            let priority = self.overlay_property(overlay, priority)?.integer_value().unwrap_or(0);
            for (key, at, is_after) in [(before, start, false), (after, end, true)] {
                let string = self.overlay_property(overlay, key)?;
                if self.str_view(string).is_some_and(|s| s.chars > 0) {
                    shown.push((at, OverlayEntry { overlay, string, priority, after: is_after, start: coordinates::text_count(start) }));
                }
            }
        }
        // By position, then in itree order: decreasing start.
        shown.sort_by_key(|&(at, entry)| (at, std::cmp::Reverse(entry.start)));
        let mut out: Vec<(usize, Vec<OverlayEntry>)> = vec![];
        for (at, entry) in shown {
            match out.last_mut() {
                Some((last, entries)) if *last == at => entries.push(entry),
                _ => out.push((at, vec![entry])),
            }
        }
        Ok(out.into_iter().map(|(at, entries)| (at, overlay_order::display_order(entries))).collect())
    }

    /// Wanted pixels and, when clipped, the buffer byte starting the last screen.
    fn mini_fit(
        &mut self,
        mini: Value,
        buffer: Value,
        spliced: Option<Spliced>,
        most: u32,
        adhoc: bool,
    ) -> Result<(u32, Option<usize>)> {
        let table = self.display_faces_for(mini, buffer)?;
        let [row, column] = self.default_cell(&table);
        let end = self.shown_text(buffer)?.len_bytes();
        let all = 0..end;
        let accessible = self.shown_text(buffer)?.accessible();
        let whole = (accessible.start.0..accessible.end.0) == all;
        let octets = spliced.is_none();
        let mut strings = spliced.unwrap_or_default();
        let hidden = whole && !self.char_property_absent(buffer, crate::properties::Key::INVISIBLE.symbol(), all.clone());
        // The layout host sees accessible text only. Narrowed buffers are sized whole.
        let measure = self.ui.has_layout() && (octets || whole && strings.needs_layout());
        if octets || hidden || measure {
            let mut shown = self.window_text_kept(mini, 0, whole.then_some(all), true, None)?;
            if measure {
                if !shown.has_segments() && strings.has_strings() {
                    shown.segments = self.apply_mini_strings(mini, &mut shown, strings)?;
                }
                let query = romacs_layout_input::Query::RowsBetween {
                    from: 0, to: shown.text.utf8.len(), row_start: true, y_limit: None,
                };
                let opts = crate::layout_view::QueryOpts { vscroll_px: Some(0), ..Default::default() };
                if let Some(romacs_layout_input::Reply::RowsBetween(span)) = self.query_shown(mini, buffer, &shown, opts, query)? {
                    let (height, start) = fit_rows(&span.rows, row, most, adhoc);
                    return Ok((height, start.map(|at| shown.buffer_byte(at))));
                }
                return Err("mini-window row geometry unavailable".into());
            }
            if let Some(segments) = shown.segments {
                strings.text = shown.text.utf8;
                strings.segments = segments;
            }
        }
        let width = self.window(mini)?.width;
        let starts = self.mini_row_starts(mini, buffer, (width, column), &strings.text)?;
        let capacity = (most / row).max(1) as usize;
        let start = (adhoc && starts.len() > capacity)
            .then(|| buffer_of(&strings.segments, starts[starts.len() - capacity], end));
        let lines = u32::try_from(starts.len().min(capacity)).unwrap_or(u32::MAX);
        Ok((lines.saturating_mul(row), start))
    }

    /// Reserve room for the continuation glyph when no right fringe can
    /// show it. Short echo-area messages need no glyph measurement.
    fn mini_row_starts(&mut self, mini: Value, buffer: Value, (width, column): (u32, u32), text: &str) -> Result<Vec<usize>> {
        let sides = self.window_sides(mini)?;
        let wrap = self.window_line_wrap(mini, buffer)?;
        let rule = self.buffer_width_rule(buffer)?;
        let area = sides.shown_width(width);
        let rows = |reserved| row_starts(text, (area.saturating_sub(reserved) / column).max(1) as usize, wrap, &rule);
        let full = rows(0);
        if sides.fringes[1] > 0 || full == rows(area / 2) { return Ok(full); }
        let glyph = self.line_glyphs(buffer)?[1].unwrap_or('\\');
        let cells = romacs_layout_input::Columns::columns(&rule, glyph).saturating_mul(column);
        let reserved = if self.ui.has_layout() {
            self.host_default_advance(glyph).map_or(cells, |(advance, _)| advance)
        } else { cells };
        Ok(rows(reserved))
    }

    /// The most pixels `max-mini-window-height` lets top-level frame ROOT's
    /// mini-window have: a line at least.
    fn most_mini_height(&mut self, root: Value) -> Result<u32> {
        let native = self.top_geometry(root)?;
        // A layer that hosts it stays inside the native window.
        let total = if self.minibuffer_host(root).is_some() { native.host.1 } else { native.height };
        let line = self.window_state.line.max(1);
        let slot = self.known_slot(crate::known::Known::MaxMiniWindowHeight);
        let limit = self.variable_value(slot)?;
        let most = match self.object_if(limit) {
            Some(Object::Float(f)) => romacs_display_protocol::px::extent64(f * f64::from(total)),
            _ => limit.integer_value().map_or(total / 4, |n| {
                u32::try_from(n.max(0)).unwrap_or(u32::MAX).saturating_mul(line)
            }),
        };
        Ok(most.clamp(line, total.max(line)))
    }

    /// xdisp.c `resize_mini_window`: give the mini-window the rows its
    /// display needs (each line's as its window wraps it without the text it
    /// hides, each as tall as its buffer's text, which may be zoomed), within
    /// `max-mini-window-height`, as
    /// `resize-mini-windows` allows: nil never resizes; `grow-only` grows
    /// the active minibuffer and otherwise fits the echo area exactly; t
    /// always fits exactly. Display starts at the beginning unless
    /// `redisplay-adhoc-scroll-in-resize-mini-windows` is nil; when the
    /// text does not fit, that variable shows its end instead. True when
    /// the mini-window is not that high yet.
    /// MINI is top-level frame ROOT's mini-window; ROOT's native height
    /// bounds it.
    pub(crate) fn resize_mini_window(&mut self, root: Value, mini: Value) -> Result<bool> {
        let value = |vm: &mut Self, k: crate::known::Known| { let slot = vm.known_slot(k); vm.variable_value(slot) };
        let mode = value(self, crate::known::Known::ResizeMiniWindows)?;
        if value(self, crate::known::Known::InhibitRedisplay)? != Value::NIL { return Ok(false); }
        let adhoc = value(self, crate::known::Known::AdhocScrollInResizeMiniWindows)? != Value::NIL;
        let (buffer, marker) = (self.window(mini)?.buffer, self.window(mini)?.start);
        self.mirror_shown(buffer)?;
        let b = self.shown_text(buffer)?;
        if adhoc {
            let begv = b.char_of_byte(b.accessible().start)?.position();
            self.set_window_start_if_moved(marker, buffer, begv)?;
        }
        if mode == Value::NIL || mode == Value::UNBOUND { return Ok(false); }
        let b = self.shown_text(buffer)?;
        let empty = b.accessible().is_empty();
        let spliced = if self.shows_octets(buffer, &(0..b.len_bytes())) {
            None
        } else {
            let range = coordinates::ByteOffset(0)..coordinates::ByteOffset(b.len_bytes());
            let text = b
                .slice_standing_in(range, &crate::text::COLUMN_STAND_INS)?
                .into_owned();
            Some(self.splice_overlay_strings(mini, buffer, &text)?)
        };
        let most = self.most_mini_height(root)?;
        let (wanted, start) = self.mini_fit(mini, buffer, spliced, most, adhoc)?;
        if let Some(byte) = start {
            let Ok(b) = self.shown_text(buffer) else { return Err("text buffer required".into()) };
            let start = b.char_of_byte(coordinates::ByteOffset(byte))?.position();
            self.set_window_start_if_moved(marker, buffer, start)?;
        }
        let old = self.top_geometry(root)?.mini;
        // grow-only's shrink to one line, then the next cycle's growth
        // (window.c shrink_mini_window), in one step.
        let grows = mode == self.known_symbol(crate::known::Known::GrowOnly) && !empty;
        let prompt = if grows { self.open_prompt() } else { None };
        let line = self.window_state.line.max(1);
        let new = old.refit(wanted, most, line, prompt);
        if new != old { self.top_geometry_mut(root)?.mini = new; }
        // The window itself: LINE may have changed since it was laid out.
        Ok(new.pixels(line) != self.window(mini)?.height)
    }

    fn set_window_start_if_moved(&mut self, marker: Value, buffer: Value, start: i64) -> Result<()> {
        if self.marker_position_value(marker)?.integer_value() != Some(start) {
            self.set_marker_object(marker, Value::integer(start)?, buffer)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_plain_ascii_line_can_skip_the_row_query() {
        for (text, query) in [("Pick: a", false), ("書名 title: ", true), ("Pick: 🙂", true), ("One\nTwo", true)] {
            let shown = Spliced { text: text.into(), ..Spliced::default() };
            assert_eq!(shown.needs_layout(), query);
        }
    }

    #[test]
    fn clipped_rows_fit_from_the_end_being_shown() {
        use romacs_layout_input::Row;
        let rows = [Row { start: 0, y: 0.0, height: 25.0 }, Row { start: 6, y: 25.0, height: 29.0 }];
        assert_eq!(fit_rows(&rows, 25, 60, true), (54, None));
        assert_eq!(fit_rows(&rows, 25, 50, true), (29, Some(6)));
        assert_eq!(fit_rows(&rows, 25, 50, false), (25, None));
    }

    #[test]
    fn overlay_controls_and_raw_bytes_keep_their_display_width() {
        let mut text = String::new();
        for code in [0, 9, 10, 31, 127, 0x3f_ff_80, 0x3f_ff_ff, 0x03be] {
            displayed(code, &mut text);
        }
        assert_eq!(text, "^@\t\n^_^?\\200\\377ξ");
    }

    /// Rows of 10 columns: continuation breaks at the edge, word wrap after
    /// the last run of spaces, or at the edge for a word that fills a row.
    #[test]
    fn rows_break_as_the_window_wraps_them() {
        let text = "aaaa bbbb cccc\nxxxxxxxxxxxxyy z";
        assert_eq!(row_starts(text, 10, LineWrap::Window, &WidthRule::plain(8)), vec![0, 10, 15, 25]);
        assert_eq!(row_starts(text, 10, LineWrap::Word, &WidthRule::plain(8)), vec![0, 10, 15, 25]);
        assert_eq!(row_starts("aaaa bbbbbb cc", 10, LineWrap::Word, &WidthRule::plain(8)), vec![0, 5]);
        assert_eq!(row_starts("aaaa bbbbbb cc", 10, LineWrap::Window, &WidthRule::plain(8)), vec![0, 10]);
        assert_eq!(row_starts("one  two three four", 10, LineWrap::Word, &WidthRule::plain(8)), vec![0, 9]);
        assert_eq!(row_starts("aaaa bbbbbbbbbbbbbbb", 10, LineWrap::Word, &WidthRule::plain(8)), vec![0, 5, 15]);
        assert_eq!(row_starts("aaaa bbbb cccc", 10, LineWrap::Truncate, &WidthRule::plain(8)), vec![0]);
        // A TAB that does not fit continues from the row's end, its stop
        // counted from the line's start; TAB_WIDTH sets the stops.
        assert_eq!(row_starts("aaaaaaaaa\tbbbb", 10, LineWrap::Window, &WidthRule::plain(8)), vec![0, 9]);
        assert_eq!(row_starts("ab\tc", 10, LineWrap::Window, &WidthRule::plain(4)), vec![0]);
        assert_eq!(row_starts("abcdefghi\tc", 10, LineWrap::Window, &WidthRule::plain(4)), vec![0, 9]);
    }

    fn ref_display_face_runs(runs: &[FaceRun], segments: &[Segment], strings: Vec<FaceRun>) -> Vec<FaceRun> {
        let mut out = strings;
        for s in segments.iter().filter(|s| !s.string) {
            let end = s.buffer + s.len;
            for run in runs.iter().filter(|r| r.bytes.start < end && s.buffer < r.bytes.end) {
                let (from, to) = (run.bytes.start.max(s.buffer), run.bytes.end.min(end));
                out.push(FaceRun { bytes: s.display + (from - s.buffer)..s.display + (to - s.buffer), face: run.face });
            }
        }
        out.sort_by_key(|r| r.bytes.start);
        let mut merged: Vec<FaceRun> = vec![];
        for run in out {
            push_merged_run(&mut merged, run);
        }
        merged
    }

    #[test]
    fn display_face_runs_and_segment_lookups_match_reference() {
        use romacs_layout_input::FaceHandle;
        let segments = vec![
            Segment { display: 0, buffer: 0, len: 0, string: true },
            Segment { display: 0, buffer: 0, len: 5, string: false },
            Segment { display: 5, buffer: 5, len: 3, string: true },
            Segment { display: 8, buffer: 5, len: 4, string: true },
            Segment { display: 12, buffer: 5, len: 10, string: false },
            Segment { display: 22, buffer: 15, len: 2, string: true },
            Segment { display: 24, buffer: 15, len: 5, string: false },
        ];
        let runs = vec![
            FaceRun { bytes: 0..3, face: FaceHandle(1) },
            FaceRun { bytes: 3..12, face: FaceHandle(2) },
            FaceRun { bytes: 12..20, face: FaceHandle(3) },
        ];
        let strings = vec![
            FaceRun { bytes: 5..8, face: FaceHandle(2) },
            FaceRun { bytes: 8..10, face: FaceHandle(4) },
            FaceRun { bytes: 10..12, face: FaceHandle(2) },
            FaceRun { bytes: 22..24, face: FaceHandle(3) },
        ];
        let expected = ref_display_face_runs(&runs, &segments, strings.clone());
        let actual = display_face_runs(&runs, &segments, strings.clone());
        assert_eq!(actual, expected);

        // Unsorted fallback parity
        let unsorted_runs = vec![runs[2].clone(), runs[0].clone(), runs[1].clone()];
        assert_eq!(display_face_runs(&unsorted_runs, &segments, strings.clone()), expected);

        // Segment binary search lookups vs linear reference
        for b in 0..=25 {
            let ref_disp = segments
                .iter()
                .find(|s| !s.string && s.buffer <= b && b < s.buffer + s.len)
                .map_or(29, |s| s.display + b - s.buffer);
            assert_eq!(display_of(&segments, b, 29), ref_disp, "display_of({b})");
            let ref_before = segments
                .iter()
                .find(|s| s.string && s.buffer == b)
                .map_or(ref_disp, |s| s.display);
            let sp = Spliced {
                text: "x".repeat(29),
                spaces: vec![],
                string_faces: vec![],
                segments: segments.clone(),
                cursors: vec![(5, 6), (15, 23)],
            };
            assert_eq!(sp.before_strings(b), ref_before, "before_strings({b})");
            let ref_cur = sp.cursors.iter().find(|&&(cb, _)| cb == b).map_or(ref_disp, |&(_, d)| d);
            assert_eq!(sp.cursor(b), ref_cur, "cursor({b})");
        }
        for d in 0..=32 {
            let ref_buf = segments
                .iter()
                .find(|s| s.display <= d && d < s.display + s.len)
                .map_or(20, |s| if s.string { s.buffer } else { s.buffer + d - s.display });
            assert_eq!(buffer_of(&segments, d, 20), ref_buf, "buffer_of({d})");
        }
    }

    #[test]
    fn splice_overlay_strings_matches_char_by_char_property_textget() {
        let mut vm = Vm::new();
        let src = r#"
(progn
  (setplist 'my-cat '(face italic cursor t))
  (setplist 'nil-cat '(face nil))
  (setq char-property-alias-alist '((face my-face-alias)))
  (setq default-text-properties '(face underline))
  (insert "hello world")
  (let ((o1 (make-overlay 1 6))
        (o2 (make-overlay 6 6))
        (o3 (make-overlay 6 12)))
    (overlay-put o1 'before-string
      (concat (propertize "PRE" 'face 'bold)
              (propertize "\x01\t\n\x7f" 'category 'my-cat)))
    (overlay-put o1 'after-string
      (concat (propertize "A1" 'my-face-alias 'shadow)
              (propertize "C1" 'cursor 1)))
    (overlay-put o2 'before-string
      (concat (propertize "C2" 'cursor 2 'category 'nil-cat 'my-face-alias 'bold)
              "é中"
              (unibyte-string 65 255)))
    (overlay-put o3 'after-string "END"))
  (list (selected-window) (current-buffer)))
"#;
        let pair = vm.eval_source_raw(src).expect("setup");
        let (window, rest) = vm.cons_pair(pair).expect("pair");
        let (buffer, _) = vm.cons_pair(rest).expect("pair2");
        let text = "hello world";
        let actual = vm.splice_overlay_strings(window, buffer, text).expect("splice");

        // Reference char-by-char implementation using property_textget
        let face = vm.known_symbol(crate::known::Known::Face);
        let cursor = vm.known_symbol(crate::known::Known::Cursor);
        let mut expected = Spliced::default();
        let mut copied = 0;
        for (at, strings) in vm.overlay_strings(window, buffer).expect("ov").into_iter().filter(|(at, _)| *at <= text.len()) {
            if at > copied {
                expected.segments.push(Segment { display: expected.text.len(), buffer: copied, len: at - copied, string: false });
                expected.text.push_str(&text[copied..at]);
            }
            copied = at;
            for string in strings {
                let seg_start = expected.text.len();
                for (i, c) in vm.str_view(string).expect("str").chars().enumerate() {
                    let start = expected.text.len();
                    displayed(c, &mut expected.text);
                    let pos = coordinates::text_count(i);
                    let value = vm.property_textget(string, pos, face).map_err(crate::forwarded::fault_text).expect("face");
                    match expected.string_faces.last_mut() {
                        Some((run, last)) if run.end == start && *last == value => run.end = expected.text.len(),
                        _ => expected.string_faces.push((start..expected.text.len(), value)),
                    }
                    if !expected.cursors.iter().any(|&(b, _)| b == at)
                        && vm.property_textget(string, pos, cursor).map_err(crate::forwarded::fault_text).expect("cursor") != Value::NIL
                    {
                        expected.cursors.push((at, start));
                    }
                }
                expected.segments.push(Segment { display: seg_start, buffer: at, len: expected.text.len() - seg_start, string: true });
            }
        }
        if text.len() > copied {
            expected.segments.push(Segment { display: expected.text.len(), buffer: copied, len: text.len() - copied, string: false });
            expected.text.push_str(&text[copied..]);
        }

        assert_eq!(actual.text, expected.text);
        assert_eq!(actual.string_faces, expected.string_faces);
        assert_eq!(actual.segments, expected.segments);
        assert_eq!(actual.cursors, expected.cursors);
    }
}
