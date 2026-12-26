//! Whole drawn characters, extended grapheme clusters: how many characters a
//! logical deletion takes (simple.el), and where a string is cut to a width
//! (romacs-truncate.el).
use super::{Fault, Leaf, Out, Value};
use crate::coordinates::ByteOffset;
use crate::prim::leaf::substring_range;
use crate::text_access::TextRef;
use std::ops::Range;
use unicode_segmentation::{GraphemeCursor, GraphemeIncomplete};

// Return the signed character count for COUNT graphemes from point.
// Negative COUNT scans backward within the accessible buffer.
defsubr! { name = "romacs--grapheme-char-count", gnu = "romacs:editing", effect = Reads,
fn romacs_grapheme_char_count(cx, count: Value) {
    let n = count.integer_value().ok_or_else(|| Fault::Wrong("fixnump", count))?;
    cx.quittable(|cx| character_count(cx, n))
}}

// Return where WIDTH columns, as `string-width' counts them, cut STRING, or
// nil when all of it fits. They show it up to there from character FROM, by
// default the first, where a grapheme must start. When FROM is t they show
// its end, which starts there. No grapheme is split, and those without a
// column at the cut are not shown. A `composition' property is not read.
defsubr! { name = "romacs--string-cut", gnu = "romacs:editing", effect = Settings,
fn romacs_string_cut(cx, string: Value, width: Value; optional from: Value) {
    let size = cx.string_shape(string)?.0;
    let backward = from == Value::TRUE;
    let from = if backward { 0 } else { substring_range(string, from, Value::NIL, size)?.start };
    let width = width.integer_value().ok_or_else(|| Fault::Wrong("fixnump", width))?;
    let width = usize::try_from(width).unwrap_or(0);
    let shown = cx.quittable(|cx| string_cut(cx, string, from, width, backward))?;
    shown.map_or(Ok(Value::NIL), |shown| super::checked_fixnum(if backward { size - shown } else { from + shown }))
}}

fn character_count(cx: &mut Leaf<'_>, n: i64) -> Out {
    let text = cx.vm_mut().current_text().map_err(Fault::Error)?;
    let TextRef::Multibyte(_) = text else { return super::checked_fixnum(n) };
    let base = text.accessible().start.0;
    let mut scan = Scan::new(text.point().0 - base, text.accessible().end.0 - base, n < 0);
    let mut remaining = n;
    while remaining != 0 && scan.step(|window| buffer_window(cx, base, window))?.is_some() {
        remaining -= remaining.signum();
    }
    let text = cx.vm_mut().current_text().map_err(Fault::Error)?;
    let end = text.position(ByteOffset(base + scan.cursor.cur_cursor())).map_err(Fault::Error)?;
    let point = text.pt().map_err(Fault::Error)?;
    // Keep the normal boundary error in delete-char or kill-region.
    super::checked_fixnum(end - point + remaining.signum())
}

/// How many characters WIDTH columns show of STRING from character FROM, or
/// BACKWARD from its end, `None` when they show all of them.
fn string_cut(cx: &mut Leaf<'_>, string: Value, from: usize, width: usize, backward: bool)
    -> Result<Option<usize>, Fault> {
    let whole = cx.vm_mut().str_view(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
    let (len, wide) = (whole.bytes.len(), whole.multibyte && whole.chars < whole.bytes.len());
    let ruler = cx.ruler(wide)?;
    let view = cx.vm_mut().str_view_from(string, from).ok_or_else(|| Fault::Wrong("stringp", string))?;
    let rest = view.bytes.len();
    let plain = if ruler.plain_ascii() { plain_run(view.bytes, width.saturating_add(1), backward) } else { 0 };
    if plain > width { return Ok(Some(width)); }
    if plain == rest { return Ok(None); }
    // The last of them may be drawn with what comes next.
    let plain = plain.saturating_sub(1);
    let (mut shown, mut chars, mut used) = (plain, plain, plain);
    let mut at = if backward { len - plain } else { len - rest + plain };
    let mut scan = Scan::new(at, len, backward);
    while let Some(next) = scan.step(|window| string_window(cx, string, window))? {
        let (count, wide) = cx.isolated_width(string, at.min(next)..at.max(next), &ruler)?;
        if used + wide > width { return Ok(Some(shown)); }
        used += wide;
        chars += count;
        at = next;
        if wide > 0 { shown = chars; }
    }
    Ok(None)
}

/// How many printable ASCII characters BYTES start with, or end with
/// BACKWARD, up to LIMIT and to what needs no poll.
fn plain_run(bytes: &[u8], limit: usize, backward: bool) -> usize {
    let limit = limit.min(crate::quit::KERNEL_CHUNK);
    let plain = |byte: &&u8| matches!(byte, b' '..=b'~');
    if backward { bytes.iter().rev().take(limit).take_while(plain).count() }
    else { bytes.iter().take(limit).take_while(plain).count() }
}

/// What part of a text a scan needs: around byte AT, before it if BEFORE.
#[derive(Clone, Copy)]
struct Window { at: usize, before: bool }

impl Window {
    /// Its bytes in a text of LEN bytes, both ends at a character boundary.
    fn range(self, len: usize, boundary: impl Fn(usize) -> bool) -> Range<usize> {
        const BYTES: usize = 1024;
        let mut start = self.at.saturating_sub(if self.before { BYTES } else { 4 });
        let mut end = if self.before { self.at } else { len.min(self.at + BYTES) };
        while !boundary(start) { start -= 1; }
        while !boundary(end) { end -= 1; }
        start..end
    }
}

/// Grapheme boundaries one after another in one direction, over a text read
/// a window at a time.
struct Scan { cursor: GraphemeCursor, backward: bool, start: usize, text: String }

impl Scan {
    fn new(at: usize, len: usize, backward: bool) -> Self {
        Scan { cursor: GraphemeCursor::new(at, len, true), backward, start: at, text: String::new() }
    }
    /// The next boundary, `None` at the text's end. READ gives where a
    /// window of the text starts, and the window.
    fn step(&mut self, mut read: impl FnMut(Window) -> Result<(usize, String), Fault>) -> Result<Option<usize>, Fault> {
        loop {
            let step = if self.backward { self.cursor.prev_boundary(&self.text, self.start) }
                else { self.cursor.next_boundary(&self.text, self.start) };
            match step {
                Ok(boundary) => return Ok(boundary),
                Err(GraphemeIncomplete::PreContext(at)) => {
                    let (start, text) = read(Window { at, before: true })?;
                    self.cursor.provide_context(&text, start);
                }
                Err(GraphemeIncomplete::NextChunk | GraphemeIncomplete::PrevChunk) =>
                    (self.start, self.text) = read(Window { at: self.cursor.cur_cursor(), before: self.backward })?,
                Err(GraphemeIncomplete::InvalidOffset) => return Err(Fault::Error("Invalid grapheme offset".into())),
            }
        }
    }
}

/// A non-Unicode character breaks on both sides, as these of its length do.
const CONTROLS: [&str; 3] = ["\u{80}", "\u{200b}", "\u{e0001}"];

/// WINDOW of the current buffer's accessible text, which starts at byte BASE.
fn buffer_window(cx: &mut Leaf<'_>, base: usize, window: Window) -> Result<(usize, String), Fault> {
    cx.native_poll()?;
    let text = cx.vm_mut().current_text().map_err(Fault::Error)?;
    let len = text.accessible().end.0 - base;
    let TextRef::Multibyte(buffer) = text else { return Err(Fault::Error("Grapheme scan of a unibyte buffer".into())) };
    let range = window.range(len, |at| buffer.store_text().is_boundary(base + at));
    // The store admits only two-, three- and four-byte non-scalars.
    let slice = buffer.slice_standing_in(ByteOffset(base + range.start)..ByteOffset(base + range.end), &CONTROLS)
        .map_err(Fault::Error)?;
    whole_window(range, slice.into_owned())
}

/// WINDOW of STRING. A unibyte string's bytes are its characters, and one
/// above 127 breaks on both sides.
fn string_window(cx: &mut Leaf<'_>, string: Value, window: Window) -> Result<(usize, String), Fault> {
    cx.native_poll()?;
    let view = cx.vm_mut().str_view(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
    let range = window.range(view.bytes.len(), |at| !view.multibyte || view.bytes.get(at).is_none_or(|byte| byte & 0xc0 != 0x80));
    let bytes = &view.bytes[range.clone()];
    if memchr::memchr(0xf8, bytes).is_some() && view.multibyte {
        return Err(Fault::Error("Grapheme scan of a character above #x1fffff".into()));
    }
    let text = if view.multibyte { crate::text::internal_with_stand_ins(bytes, &CONTROLS) }
        else { bytes.iter().map(|&byte| if byte.is_ascii() { char::from(byte) } else { '\u{1}' }).collect() };
    whole_window(range, text)
}

/// TEXT read for RANGE, whose offsets it must keep.
fn whole_window(range: Range<usize>, text: String) -> Result<(usize, String), Fault> {
    if text.len() != range.len() { return Err(Fault::Error("Grapheme scan byte length mismatch".into())); }
    Ok((range.start, text))
}
