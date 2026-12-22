//! Hiding the marks Markdown is written with, by the faces its text has
//! (`romacs-markdown-hide-markup`).
use super::super::Leaf;
use super::markdown_links::for_each_prop_run;
use super::{R, TextSlice};
use crate::Value;
use crate::buffer::PropertyEdit;
use crate::store_val::store_key;
use std::ops::Range;

/// The characters inline elements and headings are marked with, and the
/// blanks between a heading's marks and its text.
fn is_mark(byte: u8) -> bool {
    matches!(byte, b'*' | b'_' | b'~' | b'`' | b'#' | b'=' | b'\t' | b' ' | b'-')
}

/// The parts of BYTES that hold marks only (MARKS), or none, in order.
fn parts(text: &[u8], bytes: Range<usize>, marks: bool) -> impl Iterator<Item = Range<usize>> {
    let mut at = bytes.start;
    std::iter::from_fn(move || {
        let start = at + text[at..bytes.end].iter().position(|&b| is_mark(b) == marks)?;
        let length = text[start..bytes.end].iter().position(|&b| is_mark(b) != marks);
        at = length.map_or(bytes.end, |n| start + n);
        Some(start..at)
    })
}

/// What a region's `invisible` is to become: buffer bytes to hide, to show.
#[derive(Default)]
struct MarkEdits {
    hide: Vec<Range<usize>>,
    show: Vec<Range<usize>>,
}

impl Leaf<'_> {
    /// Sync `invisible` `romacs-markdown-markup` in BEG..END of the current
    /// buffer with its faces: on the mark characters whose `face` is a list
    /// of MARKUP and then one of HIDDEN, a list, and nowhere else. Text
    /// another value makes invisible is left alone. Runs no hooks and
    /// records no undo, as `markdown_fontify`.
    pub(crate) fn markdown_hide_markup(&mut self, beg: Value, end: Value, markup: Value, hidden: Value) -> R<()> {
        let (beg, end) = self.validate_region(beg, end)?;
        let buffer = self.markdown_silent_buffer()?;
        let slice = self.markdown_text_slice(beg, end)?;
        let mark = self.intern("romacs-markdown-markup");
        let edits = self.markdown_mark_edits(&slice, buffer, markup, hidden, mark)?;
        let invisible = self.vm.intern_property_key("invisible").symbol();
        let writes = [(PropertyEdit::Put(invisible, mark), edits.hide), (PropertyEdit::Remove(vec![invisible]), edits.show)];
        for (edit, ranges) in writes {
            for bytes in ranges {
                let run = slice.map.char_range(self.vm, buffer, &bytes)?;
                self.markdown_write(&edit, Value::expect_fixnum(run.start), Value::expect_fixnum(run.end), buffer)?;
            }
        }
        Ok(())
    }

    /// The changes `markdown_hide_markup` makes to SLICE of BUFFER, whose
    /// hidden marks have MARK as their `invisible`.
    fn markdown_mark_edits(&self, slice: &TextSlice, buffer: Value, markup: Value, hidden: Value, mark: Value) -> R<MarkEdits> {
        let mut edits = MarkEdits::default();
        let (Some(face), Some(invisible)) = (self.vm.property_key("face"), self.vm.property_key("invisible")) else {
            return Ok(edits);
        };
        let body = self.markdown_body(buffer)?;
        let base = slice.map.base_byte;
        let region = base..base + slice.text.len();
        let place = |r: Range<usize>| base + r.start..base + r.end;
        let resolve = |v: Option<&crate::store_val::StoreVal>| v.map_or(Value::NIL, |v| self.vm.store_pool.resolve(v));
        for_each_prop_run(body, region, store_key(face), |faced, value| {
            let marks = self.markdown_marks_p(resolve(value), markup, hidden);
            for_each_prop_run(body, faced, store_key(invisible), |run, value| {
                let within = run.start - base..run.end - base;
                match (resolve(value), marks) {
                    (Value::NIL, true) => edits.hide.extend(parts(slice.text.as_bytes(), within, true).map(place)),
                    (now, true) if now == mark => edits.show.extend(parts(slice.text.as_bytes(), within, false).map(place)),
                    (now, false) if now == mark => edits.show.push(run),
                    _ => {}
                }
                Ok(())
            })
        })?;
        Ok(edits)
    }

    /// Whether FACE is MARKUP's in an element whose marks are hidden: a list
    /// of MARKUP and then, anywhere, a member of HIDDEN.
    fn markdown_marks_p(&self, face: Value, markup: Value, hidden: Value) -> bool {
        let Some((first, mut rest)) = self.pair(face) else { return false };
        if markup == Value::NIL || first != markup { return false }
        while let Some((face, tail)) = self.pair(rest) {
            if self.markdown_memq(face, hidden) { return true }
            rest = tail;
        }
        false
    }

    fn markdown_memq(&self, item: Value, mut list: Value) -> bool {
        while let Some((first, rest)) = self.pair(list) {
            if first == item { return true }
            list = rest;
        }
        false
    }
}
