//! Signed character counts for logical grapheme deletion in simple.el.
use super::{Fault, Leaf, Out, Value};
use crate::coordinates::ByteOffset;
use crate::text_access::TextRef;
use std::borrow::Cow;
use unicode_segmentation::{GraphemeCursor, GraphemeIncomplete};

// Return the signed character count for COUNT graphemes from point.
// Negative COUNT scans backward within the accessible buffer.
defsubr! { name = "romacs--grapheme-char-count", gnu = "romacs:editing", effect = Reads,
fn romacs_grapheme_char_count(cx, count: Value) {
    let n = count.integer_value().ok_or_else(|| Fault::Wrong("fixnump", count))?;
    cx.quittable(|cx| character_count(cx, n))
}}

fn character_count(cx: &mut Leaf<'_>, n: i64) -> Out {
    let text = cx.vm_mut().current_text().map_err(Fault::Error)?;
    if n == 0 {
        return super::checked_fixnum(n);
    }
    let accessible = text.accessible();
    let base = accessible.start.0;
    let len = accessible.end.0 - base;
    let mut cursor = GraphemeCursor::new(text.point().0 - base, len, true);
    let mut remaining = n;
    let mut context = None;
    loop {
        let text = cx.vm_mut().current_text().map_err(Fault::Error)?;
        let at = context.unwrap_or_else(|| cursor.cur_cursor());
        let TextRef::Multibyte(buffer) = text else { return super::checked_fixnum(n) };
        let (start, chunk) = chunk(buffer, base, len, at, context.is_some() || n < 0)?;
        if context.take().is_some() {
            cursor.provide_context(&chunk, start);
        } else {
            match advance(&mut cursor, &mut remaining, &chunk, start) {
                Ok(end) => {
                    let pos = text.position(ByteOffset(base + end)).map_err(Fault::Error)?;
                    let point = text.pt().map_err(Fault::Error)?;
                    // Keep the normal boundary error in delete-char or kill-region.
                    return super::checked_fixnum(pos - point + remaining.signum());
                }
                Err(GraphemeIncomplete::PreContext(end)) => context = Some(end),
                Err(GraphemeIncomplete::NextChunk | GraphemeIncomplete::PrevChunk) => {}
                Err(GraphemeIncomplete::InvalidOffset) => return Err(Fault::Error("Invalid grapheme offset".into())),
            }
        }
        cx.native_poll()?;
    }
}

fn advance(
    cursor: &mut GraphemeCursor,
    remaining: &mut i64,
    chunk: &str,
    start: usize,
) -> Result<usize, GraphemeIncomplete> {
    while *remaining != 0 {
        let step = if *remaining < 0 {
            cursor.prev_boundary(chunk, start)?
        } else {
            cursor.next_boundary(chunk, start)?
        };
        if step.is_none() {
            break;
        }
        *remaining -= remaining.signum();
    }
    Ok(cursor.cur_cursor())
}

fn chunk(
    text: &crate::text::Text,
    base: usize,
    len: usize,
    at: usize,
    backward: bool,
) -> Result<(usize, Cow<'_, str>), Fault> {
    const BYTES: usize = 1024;
    // A non-Unicode character breaks on both sides. The store admits only
    // two-, three- and four-byte non-scalars, rejecting five-byte input.
    const CONTROLS: [&str; 3] = ["\u{80}", "\u{200b}", "\u{e0001}"];
    let mut start = at.saturating_sub(if backward { BYTES } else { 4 });
    let mut end = if backward { at } else { len.min(at + BYTES) };
    while !text.store_text().is_boundary(base + start) {
        start -= 1;
    }
    while !text.store_text().is_boundary(base + end) {
        end -= 1;
    }
    let range = ByteOffset(base + start)..ByteOffset(base + end);
    let slice = text.slice_standing_in(range, &CONTROLS).map_err(Fault::Error)?;
    if slice.len() != end - start {
        return Err(Fault::Error("Grapheme scan byte length mismatch".into()));
    }
    Ok((start, slice))
}
