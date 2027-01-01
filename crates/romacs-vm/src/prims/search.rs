//! GNU search.c match-register translation, in character coordinates.
use super::{Fault, Leaf, Next, Step, Value};
use crate::lstring::StrView;
use crate::regexp::{register_position, register_value};

defsubr! { name = "match-data--translate", gnu = "search.c:3062", effect = Global,
fn match_data_translate(cx, n: Value) {
    let delta = n.integer_value().ok_or_else(|| Fault::Wrong("fixnump", n))?;
    cx.translate_match_data(delta);
    Ok(Value::NIL)
}}

// A buffer replacement is replace_range with its hooks, undo and match-data
// adjustment (`romacs--replace-range'), the case conversion of the new text
// (`upcase-region' or `upcase-initials-region' from the match's adjusted
// start), then point after the new text. Registers between the steps:
//   [SUB, NEWPOINT, CASE]
defsubr! { name = "replace-match", gnu = "search.c:2344", effect = Global,
fn replace_match(cx, newtext: Value; optional fixedcase: Value, literal: Value, string: Value, subexp: Value) -> Next {
    if string != Value::NIL {
        return Ok(Step::Done(cx.replace_match(newtext, fixedcase, literal, string, subexp)?));
    }
    let (sub, start, end, case, text) = cx.buffer_replacement(newtext, fixedcase, literal, subexp)?;
    let newpoint = start + cx.string_shape(text)?.0;
    let args = vec![
        register_value(start).map_err(Fault::Error)?,
        register_value(end).map_err(Fault::Error)?,
        text,
        Value::TRUE,
    ];
    let saved = vec![Value::expect_fixnum(sub), Value::expect_fixnum(newpoint), Value::expect_fixnum(case)];
    Ok(Step::Call { f: cx.intern("romacs--replace-range"), args, then: replaced, saved })
}}

fn replaced(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let function = match saved[2].integer_value() {
        Some(1) => "upcase-region",
        Some(2) => "upcase-initials-region",
        _ => return moved(cx, Value::NIL, saved),
    };
    let sub = saved[0].saved_index();
    // A hook that ran a search may have left SUB unmatched, which
    // validate_region refuses as GNU's -1 start.
    let start = cx.match_group(sub).map_or(-1, |(start, _)| register_position(start));
    let args = vec![Value::expect_fixnum(start), saved[1], Value::NIL];
    Ok(Step::Call { f: cx.intern(function), args, then: moved, saved: saved.to_vec() })
}

// A modification hook can narrow the buffer before point moves.
fn moved(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let (_, begv, zv) = cx.point_extent()?;
    cx.goto_char_position(saved[1].integer_value().expect("newpoint").clamp(begv, zv))?;
    Ok(Step::Done(Value::NIL))
}

// fns.c searches encoded bytes after reconciling the strings' multibyteness.
// The return value and START-POS are nevertheless character coordinates.
defsubr! { name = "string-search", gnu = "fns.c:6576", effect = Pure,
fn string_search(cx, needle: Value, haystack: Value; optional start_pos: Value) {
    let needle = cx.string_ref(needle).ok_or_else(|| Fault::Wrong("stringp", needle))?;
    let (len, multibyte) = cx.string_shape(haystack)?;
    let start = if start_pos == Value::NIL { 0 } else {
        start_pos.integer_value().ok_or_else(|| Fault::Wrong("fixnump", start_pos))?
    };
    let start = usize::try_from(start).ok().filter(|&at| at <= len).ok_or_else(|| Fault::Range1(start_pos))?;
    if needle.len() > len - start { return Ok(Value::NIL); }
    // The needle's bytes as they lie, re-encoded only when its
    // representation differs from the haystack's.
    let pattern: std::borrow::Cow<'_, [u8]> = if multibyte && !needle.is_multibyte() && !needle.bytes().is_ascii() {
        let mut pattern = Vec::new();
        for &byte in needle.bytes() {
            let code = romacs_regex::emacs_char::unibyte_to_char(byte);
            let mut encoded = [0; 5];
            let width = crate::lstring::char_string(code, &mut encoded);
            pattern.extend_from_slice(&encoded[..width]);
        }
        pattern.into()
    } else if !multibyte && needle.is_multibyte() {
        let mut pattern = Vec::new();
        for code in needle.chars() {
            if code >= 128 && !romacs_regex::emacs_char::char_byte8_p(code) { return Ok(Value::NIL); }
            pattern.push(romacs_regex::emacs_char::char_to_byte8(code));
        }
        pattern.into()
    } else {
        needle.bytes().into()
    };
    // Keep the haystack cursor at START for successive searches.
    let rest = cx.string_view_from(haystack, start)?;
    let found = match *pattern {
        [byte] => memchr::memchr(byte, rest.bytes()),
        _ => memchr::memmem::find(rest.bytes(), &pattern),
    };
    Ok(match found {
        None => Value::NIL,
        Some(offset) => Value::expect_fixnum(start + character_offset(rest, offset)),
    })
}}

// A reconciled pattern starts on a character boundary. Even byte8,
// surrogates and five-byte characters have one non-continuation byte.
fn character_offset(rest: StrView<'_>, offset: usize) -> usize {
    let bytes = rest.bytes();
    if rest.chars == bytes.len() { return offset; }
    let heads = |part: &[u8]| part.iter().filter(|&&b| b & 0xc0 != 0x80).count();
    if offset <= bytes.len() - offset {
        heads(&bytes[..offset])
    } else {
        rest.chars - heads(&bytes[offset..])
    }
}

defsubr! { name = "set-match-data", gnu = "search.c:2949", effect = Global,
fn set_match_data(cx, list: Value; optional reseat: Value) {
    cx.set_match_data(list, reseat)
}}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lstring::{char_string, chars_of};

    #[test]
    fn string_search_counts_internal_characters_from_every_start() {
        let mut vm = crate::Vm::new();
        let mut cx = Leaf::new(&mut vm);
        let mut seed = 7_u32;
        for _ in 0..32 {
            let mut bytes = vec![];
            let mut offsets = vec![0];
            for _ in 0..32 {
                seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                let code = [97, 955, 0xd800, 0x1_f642, 0x20_0000, 0x3f_ff7f, 0x3f_ff80, 0x3f_ffff][(seed >> 29) as usize];
                let mut encoded = [0; 5];
                let width = char_string(code, &mut encoded);
                bytes.extend_from_slice(&encoded[..width]);
                offsets.push(bytes.len());
            }
            bytes.push(b'!'); // Every nonempty suffix has exactly one hit.
            offsets.push(bytes.len());
            let text = cx.make_string(bytes.clone(), true);
            for &hit in &offsets {
                let needle = cx.make_string(bytes[hit..].to_vec(), true);
                for (start, &from) in offsets.iter().enumerate() {
                    let expected = if hit == bytes.len() {
                        Value::expect_fixnum(start)
                    } else if from <= hit {
                        Value::expect_fixnum(start + chars_of(&bytes[from..hit], true).count())
                    } else {
                        Value::NIL
                    };
                    assert_eq!(string_search(&mut cx, needle, text, Value::expect_fixnum(start)).ok(), Some(expected));
                }
            }
        }
    }

    #[test]
    fn string_search_reconciles_raw_bytes_without_changing_match_data() {
        let mut vm = crate::Vm::new();
        let result = vm.eval_source(r#"(progn
            (string-match "b" "abc")
            (list (string-search (unibyte-string 255) (string 955 255 4194303) 1)
                  (string-search (string 4194176) (unibyte-string 255 128))
                  (string-search (string 955) (unibyte-string 187))
                  (match-beginning 0) (match-end 0)))"#).and_then(crate::Local::display);
        assert_eq!(result.as_deref().ok(), Some("(2 1 nil 1 2)"));
    }
}
