//! Search borrowed subjects in byte coordinates. Convert only positions
//! the caller will return to Lisp or publish as match data.
use super::{Fault, SearchResult, chunked, fixnum};
use crate::{Primitive, Value, coordinates::{ByteOffset, CharOffset, text_count}, lstring::StrView, text_access::TextRef};
use crate::line_events::Registers;
use romacs_store::Cursor;
use romacs_regex::{self as regex, Answer, CompiledPattern, Quit, Stop, SyntaxLookup};

#[derive(Clone, Copy)]
pub(super) enum Subject {
    String(Value),
    Buffer(usize),
    Literal(usize),
}

pub(super) struct BufferSearch {
    pub(super) looking: bool,
    count: i64,
    pub(super) limit: usize,
}

pub(super) enum Outcome {
    Looking(bool),
    Found(usize, usize),
    Missing,
}

/// Internal multibyte text starts each character with a non-continuation byte.
fn characters_in(bytes: &[u8]) -> usize {
    bytes.iter().filter(|&&b| b & 0xc0 != 0x80).count()
}

/// Count from the nearest known offset: the start, the end or the
/// previous conversion. A match near the last costs the distance from it.
pub(super) fn string_positions(view: StrView<'_>, mut last: (usize, usize)) -> impl FnMut(usize) -> usize {
    let end = (view.bytes.len(), view.chars);
    move |byte| {
        if !view.multibyte || end.0 == end.1 { return byte; }
        let byte = byte.min(end.0);
        // Compared one by one: a minimum over an iterator made a match cost
        // a tenth more instructions.
        let (mut at, mut chars) = last;
        if byte < at.abs_diff(byte) { (at, chars) = (0, 0); }
        if end.0 - byte < at.abs_diff(byte) { (at, chars) = end; }
        let counted = if byte >= at {
            chars + characters_in(&view.bytes[at..byte])
        } else {
            chars - characters_in(&view.bytes[byte..at])
        };
        last = (byte, counted);
        counted
    }
}

pub(super) fn string_start(string: Value, start: Value, chars: usize) -> SearchResult<usize> {
    if start == Value::NIL { return Ok(0); }
    string_offset(fixnum(start)?, chars).ok_or_else(|| Fault::Signal("args-out-of-range", vec![string, start]))
}

/// Both `string-match` and `match-string` count negative offsets from the end.
pub(super) fn string_offset(position: i64, chars: usize) -> Option<usize> {
    let at = if position < 0 { text_count(chars) + position } else { position };
    usize::try_from(at).ok().filter(|&at| at <= chars)
}

/// Convert the groups that took part in place.
pub(super) fn place_registers(registers: &mut Registers, mut at: impl FnMut(usize) -> usize) {
    for (start, end) in registers.iter_mut().flatten() { (*start, *end) = (at(*start), at(*end)); }
}

/// GNU `at_dot` compares text pointers. A standalone string can never
/// contain the buffer's point. GROUPS, if given, get those of the match.
pub(super) fn find(quit: Quit<'_>, pattern: &CompiledPattern, syntax: &dyn SyntaxLookup, bytes: &[u8], from: usize,
                   groups: Option<&mut Registers>) -> Answer {
    let mut search = regex::Search::default();
    let found = search.find(pattern, whole(bytes, syntax, quit), from, bytes.len())?;
    if let (Some(_), Some(groups)) = (found, groups) {
        groups.clear();
        groups.extend(search.groups());
    }
    Ok(found)
}

/// All of a string's BYTES.
pub(super) fn whole<'a>(bytes: &'a [u8], syntax: &'a dyn SyntaxLookup, quit: Quit<'a>) -> regex::Window<'a> {
    regex::Window { text: bytes, stop: bytes.len(), more: false, syntax, point: usize::MAX, quit }
}

/// The character of VIEW where a match starts, and with SAVE its registers.
pub(super) fn string_match(quit: Quit<'_>, pattern: &CompiledPattern, syntax: &dyn SyntaxLookup, view: StrView<'_>,
                           origin: (usize, usize), mut save: Option<&mut Registers>) -> Result<Option<usize>, Stop> {
    let Some(found) = find(quit, pattern, syntax, view.bytes, origin.0, save.as_deref_mut())? else { return Ok(None) };
    let mut position = string_positions(view, origin);
    if let Some(registers) = save && view.multibyte && view.chars != view.bytes.len() {
        place_registers(registers, &mut position);
    }
    Ok(Some(position(found.start)))
}

pub(super) fn repeat_count(p: Primitive, repeat: Value) -> SearchResult<i64> {
    let count = if p == Primitive::LookingAt || repeat == Value::NIL { 1 } else { fixnum(repeat)? };
    Ok(if matches!(p, Primitive::ReSearchBackward | Primitive::SearchBackward) { -count } else { count })
}

/// Whether PATTERN cannot match at TEXT's point for the byte there, which
/// CURSOR reads: the chunk it finds is the one the match then starts in.
#[inline]
pub(super) fn fast_reject<'a>(text: TextRef<'a>, cursor: &mut Cursor<'a>, pattern: &CompiledPattern) -> bool {
    let point = text.point().0;
    let first = if point >= text.accessible().end.0 { None } else {
        match cursor.internal_bytes_at(point) {
            Some((bytes, start)) => bytes.get(point - start).copied(),
            None => text.store_text().bytes(point..point + 1).first().copied(),
        }
    };
    pattern.rejects_first_byte(first)
}

fn buffer_position(text: TextRef<'_>, byte: usize) -> SearchResult<usize> {
    #[cfg(test)]
    if text.multibyte() { super::note(&super::CONVERTED, 1); }
    Ok(text.char_of_byte(ByteOffset(byte))?.0 + 1)
}

/// Bytes are characters in most texts. In another, pay for one store
/// position lookup per match: the rest of the registers lie close together,
/// so count within the matched text.
fn place_buffer_registers(text: TextRef<'_>, registers: &mut Registers) -> SearchResult<()> {
    if !text.multibyte() || text.store_text().is_ascii() {
        place_registers(registers, |byte| byte + 1);
        return Ok(());
    }
    let mut groups = registers.iter().flatten();
    let Some(&whole) = groups.next() else { return Ok(()) };
    let (first, last) = groups.fold(whole, |(lo, hi), &(start, end)| (lo.min(start), hi.max(end)));
    let base = buffer_position(text, first)?;
    let bytes = text.store_text().bytes(first..last);
    place_registers(registers, |byte| base + characters_in(&bytes[..byte - first]));
    Ok(())
}

impl BufferSearch {
    /// Check the side of point before clipping to the accessible text.
    #[inline]
    pub(super) fn new(text: TextRef<'_>, p: Primitive, count: i64, bound: Option<i64>) -> SearchResult<Self> {
        let visible = text.accessible();
        let limit = if let Some(bound) = bound {
            let point = text_count(buffer_position(text, text.point().0)?);
            if if count > 0 { bound < point } else { bound > point } {
                return Err(Fault::Text("error", "Invalid search bound (wrong side of point)".into()));
            }
            let offset = CharOffset::clipped(bound, text.len_chars());
            #[cfg(test)]
            if text.multibyte() { super::note(&super::CONVERTED, 1); }
            text.byte_of_char(offset)?.clamp(visible.start, visible.end)
        } else if count > 0 { visible.end } else { visible.start };
        Ok(Self { looking: p == Primitive::LookingAt, count, limit: limit.0 })
    }

    /// What came of it. REGISTERS, if given and empty, get the last match
    /// even if a later one failed.
    #[inline]
    pub(super) fn run<'a>(&self, text: TextRef<'a>, cursor: &mut Cursor<'a>, query: chunked::Query<'_>, mut registers: Option<&mut Registers>)
        -> SearchResult<Result<Outcome, Stop>> {
        let mut search = chunked::ChunkSearch::new(text);
        let point = search.run_repeat(cursor, query, self.looking, self.count, self.limit, registers.as_deref_mut());
        if let Some(registers) = &mut registers { place_buffer_registers(text, registers)?; }
        Ok(match point {
            Err(stop) => Err(stop),
            Ok(point) if self.looking => Ok(Outcome::Looking(point.is_some())),
            Ok(None) => Ok(Outcome::Missing),
            Ok(Some(point)) => {
                let whole = registers.and_then(|registers| registers.first().copied().flatten());
                let at = match whole {
                    Some((start, end)) => if self.count > 0 { end } else { start },
                    None => buffer_position(text, point)?,
                };
                Ok(Outcome::Found(point, at))
            }
        })
    }
}
