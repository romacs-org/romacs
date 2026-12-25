//! Text folded for searching (`romacs_core::search_fold`), for Lisp.
use super::{Fault, Value};
use crate::data::StrBytes;
use crate::lstring::{StrView, char_string, low_byte};
use crate::quit::{KERNEL_CHUNK, NativeStop};
use romacs_core::search_fold::{fold_char, source_span};
use romacs_regex::emacs_char::{char_to_byte8, unibyte_to_char};

// (romacs-search-fold STRING): STRING as it is searched, without case or
// accents: "αντωνησ" for "Αντώνης", "O’Møller" as "o'moller".  Raw bytes and
// characters outside Unicode stay as they are.  STRING itself when that is
// what it folds to, else a new string without text properties; an accent
// written as a character of its own is left out, so it may be shorter.
defsubr! { name = "romacs-search-fold", gnu = "romacs:search", effect = Pure,
fn romacs_search_fold(cx, string: Value) {
    let view = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
    let multibyte = view.is_multibyte();
    let bytes = if view.bytes().len() <= KERNEL_CHUNK {
        let mut bytes = StrBytes::with_capacity(view.bytes().len());
        append_folded(&mut bytes, view.chars(), multibyte);
        bytes
    } else {
        let copy = cx.string_view(string)?;
        cx.quittable(|cx| cx.unless_stopped(|stop| folded_polled(copy.view(), || stop.due())))?
    };
    if cx.string_ref(string).is_some_and(|view| *view.bytes() == *bytes) { return Ok(string); }
    Ok(cx.make_string(bytes, multibyte))
}}

// (romacs-search-folded PART TEXT &optional START): where PART first is in
// TEXT from START on, both as `romacs-search-fold' has them: (BEG . END),
// positions in TEXT as it is, or nil.  A character is found whole, with the
// accents after it: "s" is all of "ß".  An empty PART is found at START.
defsubr! { name = "romacs-search-folded", gnu = "romacs:search", effect = Pure,
fn romacs_search_folded(cx, part: Value, text: Value; optional start: Value) {
    let (len, _) = cx.string_shape(text)?;
    let from = if start == Value::NIL { 0 } else {
        let at = start.integer_value().ok_or_else(|| Fault::Wrong("fixnump", start))?;
        usize::try_from(at).ok().filter(|&at| at <= len).ok_or_else(|| Fault::Range1(start))?
    };
    let found = cx.quittable(|cx| {
        let mut stop = cx.native_stop();
        loop {
            let (part, text) = (cx.string_view_from(part, 0)?, cx.string_view_from(text, from)?);
            match find_folded(part, text, || stop.due()) {
                Search::Found(beg, end) => return Ok(Some((from + beg, from + end))),
                Search::Absent => return Ok(None),
                Search::Stopped => cx.native_poll()?,
            }
            stop = NativeStop::never();
        }
    })?;
    Ok(found.map_or(Value::NIL, |(beg, end)| cx.cons(Value::expect_fixnum(beg), Value::expect_fixnum(end))))
}}

/// How a search ended.
enum Search {
    /// It is there, from and to these characters of the text.
    Found(usize, usize),
    Absent,
    /// Told to stop before it was known.
    Stopped,
}

/// Where `part` first is in `text`, both folded.  `stopped` is asked between
/// parts of either whether to stop.
fn find_folded(part: StrView<'_>, text: StrView<'_>, stopped: impl Fn() -> bool) -> Search {
    let mut wanted = Vec::with_capacity(part.len());
    for codes in part.char_parts(KERNEL_CHUNK) {
        if stopped() { return Search::Stopped; }
        codes.for_each(|code| fold_code(code, part.is_multibyte(), &mut |code| wanted.push(code)));
    }
    if wanted.is_empty() { return Search::Found(0, 0); }
    let (mut folded, mut sources, mut chars) = (Vec::new(), Vec::new(), 0);
    let mut found = None;
    'text: for codes in text.char_parts(KERNEL_CHUNK) {
        if stopped() { return Search::Stopped; }
        for code in codes {
            let before = folded.len();
            fold_code(code, text.is_multibyte(), &mut |code| {
                folded.push(code);
                sources.push(chars);
            });
            chars += 1;
            // Found, it goes on to the next letter: accents may follow.
            if found.is_some() && folded.len() > before { break 'text; }
            found = found.or_else(|| (before + 1..=folded.len()).find(|&end| folded[..end].ends_with(&wanted)));
        }
    }
    sources.push(chars);
    let Some(end) = found else { return Search::Absent };
    let (beg, end) = source_span(&sources, (end - wanted.len(), end));
    Search::Found(beg, end)
}

/// The bytes of a long `view`'s text folded; None when `stopped`, asked
/// between its parts, says to stop.
fn folded_polled(view: StrView<'_>, stopped: impl Fn() -> bool) -> Option<StrBytes> {
    let mut bytes = StrBytes::with_capacity(view.bytes().len());
    for part in view.char_parts(KERNEL_CHUNK) {
        if stopped() { return None; }
        append_folded(&mut bytes, part, view.is_multibyte());
    }
    Some(bytes)
}

/// Add what `codes`, of a string that is `multibyte` or not, fold to.
fn append_folded(bytes: &mut StrBytes, codes: impl Iterator<Item = u32>, multibyte: bool) {
    let mut encoded = [0; 5];
    for code in codes {
        fold_code(code, multibyte, &mut |code| {
            if multibyte {
                let width = char_string(code, &mut encoded);
                bytes.extend_from_slice(&encoded[..width]);
            } else {
                bytes.push(char_to_byte8(code));
            }
        });
    }
}

/// Give EMIT what `code`, of a string that is `multibyte` or not, folds to.
/// What is no Unicode character folds to itself, as does the raw byte that a
/// unibyte string's byte above ASCII is.
fn fold_code(code: u32, multibyte: bool, emit: &mut impl FnMut(u32)) {
    let code = if multibyte { code } else { unibyte_to_char(low_byte(code)) };
    match char::from_u32(code) {
        Some(c) => fold_char(c, &mut |c| emit(u32::from(c))),
        None => emit(code),
    }
}

#[cfg(test)]
mod tests {
    use super::{KERNEL_CHUNK, Search, StrView, find_folded};
    use crate::Vm;
    use std::cell::Cell;

    /// Places are those of the text as it is, though an accent of its own
    /// and an ß make its fold as long as it is with other places.
    #[test]
    fn a_folded_part_is_found_where_it_is_in_the_text() {
        let mut vm = Vm::new();
        for (args, expected) in [
            (r#""ανατομια" "Η ΑΝΑΤΟΜΊΑ""#, "(2 . 10)"),
            (r#""e\u0301 stra" "Cafe\u0301 Straße""#, "(3 . 10)"),
            (r#""asse" "e\u0301 Straße""#, "(6 . 9)"),
            (r#""s" "Straße" 1"#, "(4 . 5)"),
            (r#""cafe" "Cafe\u0301""#, "(0 . 5)"),
            // Each accent after it, as polytonic Greek has them.
            (r#""ω" "τω\u0313\u0301ν""#, "(1 . 4)"),
            (r#""a" "banana" 4"#, "(5 . 6)"),
            (r#""an" "banana" 4"#, "nil"),
            (r#""\u0301" "ab" 2"#, "(2 . 2)"),
            // The same raw byte, whichever kind of string holds it.
            ("(unibyte-string 201) (string 201 4194249)", "(1 . 2)"),
        ] {
            let value = vm.eval_source_raw(&format!("(romacs-search-folded {args})")).unwrap();
            assert_eq!(vm.display(value).unwrap(), expected, "{args}");
        }
    }

    /// Told to stop once the part is read, it stops in the text.
    #[test]
    fn a_long_text_is_not_read_to_its_end_once_told_to_stop() {
        let bytes = "É".repeat(KERNEL_CHUNK);
        let view = |bytes, chars| StrView { bytes, chars, multibyte: true };
        let asked = Cell::new(0);
        let found = find_folded(view(b"a", 1), view(bytes.as_bytes(), KERNEL_CHUNK), || asked.replace(asked.get() + 1) == 1);
        assert!(matches!(found, Search::Stopped));
    }

    #[test]
    fn folds_text_and_keeps_what_is_no_text() {
        let mut vm = Vm::new();
        for (source, expected) in [
            ("(romacs-search-fold \"Συλλογή της ΑΝΑΤΟΜΊΑΣ, 1\")", "\"συλλογη τησ ανατομιασ, 1\""),
            // Itself when nothing changes, with its properties.
            ("(let ((s (propertize \"ascii 1\" 'p 1))) (eq s (romacs-search-fold s)))", "t"),
            // Bytes: \\311 is no É.  A raw byte, a surrogate and a code past Unicode.
            ("(let ((s (romacs-search-fold (unibyte-string 65 201)))) (list (multibyte-string-p s) (append s nil)))", "(nil (97 201))"),
            ("(append (romacs-search-fold (string 201 4194249 55296 2097152)) nil)", "(101 4194249 55296 2097152)"),
            // Longer than one part between two polls.
            ("(let ((s (romacs-search-fold (make-string 20000 ?Ά)))) (list (length s) (aref s 19999)))", "(20000 945)"),
        ] {
            let value = vm.eval_source_raw(source).unwrap();
            assert_eq!(vm.display(value).unwrap(), expected, "{source}");
        }
    }
}
