//! GNU search.c:2344 replace-match: the string replacement, and the buffer
//! replacement up to `replace_range` (prims/search.rs).
use super::{Fault, Leaf, Value, data};
use crate::prim::prims::{concat::JoinKind, string_ops::PieceBuilder};
use crate::quit::{KERNEL_CHUNK, Steps};
use crate::regexp::{register_position, register_value};

#[derive(Clone, Copy)]
enum Part {
    /// Already-resolved byte range `a..b` in a string.
    Bytes(Value, usize, usize),
    /// Match group `index` (1..=9) with character range `a..b` in `string`.
    Group(Value, u8, usize, usize),
}

impl Part {
    fn value(self) -> Value {
        match self { Self::Bytes(v, ..) | Self::Group(v, ..) => v }
    }
    fn non_empty(self) -> bool {
        match self { Self::Bytes(_, a, b) | Self::Group(_, _, a, b) => a < b }
    }
}

const INVALID_BACKSLASH: &str = "Invalid use of `\\' in replacement text";

fn invalid_match_range(start: usize, end: usize) -> Fault {
    match (register_value(start), register_value(end)) {
        (Ok(a), Ok(b)) => Fault::Range(a, b),
        (Err(error), _) | (_, Err(error)) => Fault::Error(error),
    }
}

/// Convert before interpreting backslashes so a text character can never
/// alias an escape or a group number through its low byte.
fn replacement_codes(view: crate::lstring::StrView<'_>, multibyte: bool) -> std::result::Result<Vec<u32>, Fault> {
    if view.is_multibyte() == multibyte { return Ok(view.chars().collect()); }
    if multibyte {
        return Ok(view.bytes().iter().copied().map(romacs_regex::emacs_char::unibyte_to_char).collect());
    }
    view.chars().map(|c| crate::insdel::text_octet(c).map(u32::from).map_err(Fault::Error)).collect()
}

impl Leaf<'_> {
    /// The registers of match group N, if it matched.
    pub(crate) fn match_group(&self, n: usize) -> Option<(usize, usize)> {
        self.vm.mutator.regexp.group(n)
    }
    pub fn translate_match_data(&mut self, delta: i64) {
        self.vm.mutator.regexp.translate(delta);
    }
    pub fn set_match_data(&mut self, list: Value, reseat: Value) -> std::result::Result<Value, Fault> {
        self.vm.regexp_set_match_data(list, reseat)
    }

    /// `save-match-data` begins (`match_save.rs`): its save's id.
    pub(crate) fn match_data_save(&mut self, buffer: Value) -> std::result::Result<Value, Fault> {
        self.vm.match_data_save(buffer).map_err(Fault::Error)
    }
    /// `save-match-data` ends: the match data its save SAVED held, back.
    pub(crate) fn match_data_restore(&mut self, saved: Value, buffer: Value) -> std::result::Result<(), Fault> {
        self.vm.match_data_restore(saved, buffer).map_err(Fault::Error)
    }
    /// error (): MESSAGE through `format-message', as `text-quoting-style'
    /// renders its quotes.
    fn formatted_error(&mut self, message: &str) -> Fault {
        let template = self.string(message);
        match self.format_message(template, &[]) {
            Ok(text) => {
                let data = self.cons(text, Value::NIL);
                Fault::Signal(self.intern("error"), data)
            }
            Err(fault) => fault,
        }
    }


    /// `Freplace_match`'s checks before either replacement: NEWTEXT and
    /// STRING are strings, a search succeeded and SUBEXP names one of its
    /// registers. Returns SUB and its matched START..END, or signals when
    /// that subexpression did not match.
    fn replace_match_group(&mut self, newtext: Value, string: Value, subexp: Value) -> std::result::Result<(usize, usize, usize), Fault> {
        self.string_shape(newtext)?;
        if string != Value::NIL { self.string_shape(string)?; }
        let register_count = self.vm.mutator.regexp.groups.len();
        if !self.vm.mutator.regexp.succeeded || register_count == 0 {
            return Err(self.formatted_error("`replace-match' called before any match found"));
        }
        let sub = if subexp == Value::NIL { 0 } else {
            let n = self.bigint_value(subexp).ok_or_else(|| Fault::Wrong("integerp", subexp))?;
            let last = Value::integer(register_count - 1).map_err(Fault::Error)?;
            usize::try_from(n).ok().filter(|&n| n < register_count)
                .ok_or_else(|| Fault::Range3(subexp, Value::expect_fixnum(0), last))?
        };
        let Some((start, end)) = self.match_group(sub) else {
            let condition = self.intern("error");
            let message = self.string("replace-match subexpression does not exist");
            let tail = self.cons(subexp, Value::NIL);
            let data = self.cons(message, tail);
            return Err(Fault::Signal(condition, data));
        };
        Ok((sub, start, end))
    }

    /// The `case_action` `Freplace_match` infers from the replaced text
    /// MATCHED (unibyte when not MULTIBYTE): 0 to leave NEWTEXT as it is,
    /// 1 to upcase it, 2 to upcase its initials.
    fn replace_case_action(&mut self, matched: &[u32], multibyte: bool) -> std::result::Result<u8, Fault> {
        // The word flags of a newline (the word before the match, as GNU
        // starts it) and then of each matched character, in one reading.
        let codes: Vec<u32> = std::iter::once(u32::from(b'\n')).chain(matched.iter().copied()).collect();
        let defaults: Vec<u8> = codes.iter().map(|&c| {
            match romacs_regex::standard_syntax_class_for_code(c) {
                romacs_regex::SyntaxClass::Word => 1,
                romacs_regex::SyntaxClass::Symbol => 2,
                _ => 0,
            }
        }).collect();
        let words = self.casing_word_flags(&codes, &defaults)?;
        // A unibyte buffer's bytes from 128 up map as raw-byte characters.
        let codes: Vec<u32> = matched.iter().map(|&code| {
            if !multibyte && code >= 128 { code + crate::lstring::BYTE8_OFFSET } else { code }
        }).collect();
        let codes = codes.as_slice();
        let (ups, downs) = (self.case_mapping_characters(codes, true)?, self.case_mapping_characters(codes, false)?);
        let (mut lowercase, mut uppercase, mut multiletter, mut nonuppercase_initial) = (false, false, false, false);
        for (i, &code) in codes.iter().enumerate() {
            let previous_word = words[i];
            let upper = ups[i] != code;
            if !upper && downs[i] != code {
                lowercase = true;
                if previous_word { multiletter = true; } else { nonuppercase_initial = true; }
            } else if upper {
                uppercase = true;
                if previous_word { multiletter = true; }
            } else if !previous_word {
                nonuppercase_initial = true;
            }
        }
        Ok(if !lowercase && multiletter { 1 }
            else if !nonuppercase_initial && multiletter { 2 }
            else { u8::from(!nonuppercase_initial && uppercase) })
    }

    /// The characters of FROM..TO of the current buffer: a unibyte
    /// buffer's bytes.
    fn buffer_codes(&mut self, from: usize, to: usize) -> std::result::Result<(Vec<u32>, bool), Fault> {
        let text = self.region_text(register_position(from), register_position(to))?;
        let view = self.string_view(text)?;
        Ok((view.chars().collect(), view.multibyte))
    }

    /// `Freplace_match` on the current buffer up to `replace_range`: the
    /// checks, the `case_action`, and NEWTEXT with its `\` substitutions
    /// made as GNU makes them for a buffer (`\?` signals there). Returns
    /// SUB, its START..END, the `case_action` and the text to insert.
    pub fn buffer_replacement(&mut self, newtext: Value, fixedcase: Value, literal: Value, subexp: Value) -> std::result::Result<(usize, usize, usize, u8, Value), Fault> {
        let (sub, start, end) = self.replace_match_group(newtext, Value::NIL, subexp)?;
        let (_, begv, zv) = self.point_extent()?;
        if register_position(start) < begv || register_position(end) > zv {
            return Err(invalid_match_range(start, end));
        }
        let replacement = self.string_view(newtext)?;
        let case = if fixedcase == Value::NIL && replacement.chars != 0 {
            let (matched, multibyte) = self.buffer_codes(start, end)?;
            self.replace_case_action(&matched, multibyte)?
        } else { 0 };
        if literal != Value::NIL || !replacement.bytes.contains(&b'\\') {
            return Ok((sub, start, end, case, newtext));
        }
        let multibyte = self.buffer_multibyte()?;
        let chars = replacement_codes(replacement.view(), multibyte)?;
        let register_count = self.vm.mutator.regexp.groups.len();
        let mut out = Vec::with_capacity(chars.len());
        let mut i = 0;
        while i < chars.len() {
            let c = chars[i];
            i += 1;
            if c != u32::from(b'\\') { out.push(c); continue; }
            let c = chars.get(i).copied();
            i += 1;
            // A register past the match's signals; one that did not match,
            // or whose start is below 1 (a string's match), inserts nothing.
            let (a, b) = match c.and_then(char::from_u32) {
                Some('&') => (start, end),
                Some(n @ '1'..='9') if (n as usize - '0' as usize) < register_count => match self.match_group(n as usize - '0' as usize) {
                    Some(range) if range.0 >= 1 => range,
                    _ => continue,
                },
                Some('\\') => { out.push(u32::from(b'\\')); continue; }
                _ => return Err(self.formatted_error(INVALID_BACKSLASH)),
            };
            out.extend(self.buffer_codes(a, b)?.0);
        }
        let bytes = if multibyte {
            let mut bytes = Vec::with_capacity(out.len());
            for c in out {
                let mut encoded = [0; 5];
                let n = crate::lstring::char_string(c, &mut encoded);
                bytes.extend_from_slice(&encoded[..n]);
            }
            bytes
        } else {
            out.into_iter().map(crate::insdel::integer_octet).collect::<crate::Result<_>>().map_err(Fault::Error)?
        };
        Ok((sub, start, end, case, self.make_string(bytes, multibyte)))
    }

    /// `Freplace_match` on STRING: the string of the pieces around the match
    /// and of NEWTEXT, read in place and copied once.
    pub fn replace_match(&mut self, newtext: Value, fixedcase: Value, literal: Value, string: Value, subexp: Value) -> std::result::Result<Value, Fault> {
        self.quittable(|cx| cx.replace_match_inner(newtext, fixedcase, literal, string, subexp))
    }

    fn replace_match_inner(&mut self, newtext: Value, fixedcase: Value, literal: Value, string: Value, subexp: Value) -> std::result::Result<Value, Fault> {
        let (_, start, end) = self.replace_match_group(newtext, string, subexp)?;
        let (sb, eb) = self.string_char_byte_range(string, start, end)?;
        let (source_bytes, source_multibyte) = {
            let v = self.vm.str_view(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
            (v.bytes.len(), v.multibyte)
        };
        let (new_chars, new_bytes, new_multibyte, has_backslash) = {
            let v = self.vm.str_view(newtext).ok_or_else(|| Fault::Wrong("stringp", newtext))?;
            (v.chars, v.bytes.len(), v.multibyte, literal == Value::NIL && memchr::memchr(b'\\', v.bytes).is_some())
        };
        let case_action = if fixedcase == Value::NIL && new_chars != 0 {
            let matched: Vec<u32> = self.string_view_from(string, start)?.chars().take(end - start).collect();
            self.replace_case_action(&matched, source_multibyte)?
        } else { 0 };
        let literal = !has_backslash;
        if literal && case_action == 0 {
            let parts = [Part::Bytes(string, 0, sb), Part::Bytes(newtext, 0, new_bytes), Part::Bytes(string, eb, source_bytes)];
            return self.join_replacement_parts(&parts, source_multibyte || new_multibyte);
        }
        let mut parts = vec![Part::Bytes(string, 0, sb)];
        let used_newtext = if literal {
            parts.push(Part::Bytes(newtext, 0, new_bytes));
            true
        } else {
            self.string_substitutions(newtext, Part::Bytes(string, sb, eb), &mut parts)?
        };
        let multibyte = source_multibyte || (new_multibyte && (literal || used_newtext));
        if case_action != 0 {
            let mut middle_multibyte = false;
            for &part in &parts[1..] {
                middle_multibyte |= part.non_empty() && self.string_shape(part.value())?.1;
            }
            let middle = self.join_replacement_parts(&parts[1..], middle_multibyte)?;
            let middle = if case_action == 1 { self.case_convert(middle, false)? }
                else { crate::prim::prims::capitalize::capitalized(self, middle, true)? };
            let middle_bytes = self.vm.str_view(middle).ok_or_else(|| Fault::Wrong("stringp", middle))?.bytes.len();
            parts.truncate(1);
            parts.push(Part::Bytes(middle, 0, middle_bytes));
        }
        parts.push(Part::Bytes(string, eb, source_bytes));
        self.join_replacement_parts(&parts, multibyte)
    }

    fn string_char_byte_range(&self, value: Value, a: usize, b: usize) -> std::result::Result<(usize, usize), Fault> {
        let view = self.vm.str_view(value).ok_or_else(|| Fault::Wrong("stringp", value))?;
        if a > b || b > view.chars {
            return Err(invalid_match_range(a, b));
        }
        if !view.multibyte || view.bytes.len() == view.chars {
            return Ok((a, b));
        }
        let len = view.bytes.len();
        let ba = len - self.vm.str_view_from(value, a).ok_or_else(|| Fault::Wrong("stringp", value))?.bytes.len();
        let bb = len - self.vm.str_view_from(value, b).ok_or_else(|| Fault::Wrong("stringp", value))?.bytes.len();
        Ok((ba, bb))
    }

    fn resolve_part(&self, part: Part, groups: &mut [Option<(usize, usize)>; 10]) -> std::result::Result<(Value, usize, usize), Fault> {
        match part {
            Part::Bytes(v, ba, bb) => Ok((v, ba, bb)),
            Part::Group(v, idx, ca, cb) => {
                let slot = &mut groups[usize::from(idx)];
                let (ba, bb) = if let Some(range) = *slot {
                    range
                } else {
                    let range = self.string_char_byte_range(v, ca, cb)?;
                    *slot = Some(range);
                    range
                };
                Ok((v, ba, bb))
            }
        }
    }

    fn visit_replacement_parts(
        &mut self, parts: &[Part], groups: &mut [Option<(usize, usize)>; 10],
        mut visit: impl FnMut(&super::ConcatPart<'_>, std::ops::Range<usize>) -> std::result::Result<(), Fault>,
    ) -> std::result::Result<(), Fault> {
        let mut steps = Steps::default();
        for &piece in parts {
            if steps.tick() { self.native_poll()?; }
            let (value, mut at, end) = self.resolve_part(piece, groups)?;
            while at < end {
                let part = self.concat_part(value).ok_or_else(|| Fault::Wrong("stringp", value))?;
                let chunk = crate::lstring::byte_parts(&part.bytes[at..end], part.multibyte, KERNEL_CHUNK)
                    .next().unwrap_or_default();
                let next = at + chunk.len();
                visit(&part, at..next)?;
                at = next;
                if at < end { self.native_poll()?; }
            }
        }
        Ok(())
    }

    /// The string of PARTS, each a resolved byte slice or cached match group.
    /// Keep the old multibyte flag for all-ASCII output, including empty slices.
    fn join_replacement_parts(&mut self, parts: &[Part], multibyte: bool) -> std::result::Result<Value, Fault> {
        let mut group_bytes = [None; 10];
        let mut kind = JoinKind::ascii(multibyte);
        let mut total = 0usize;
        let mut extra = 0usize;
        let mut shrink = 0usize;
        let exhausted = || Fault::Error("Memory exhausted".into());
        self.visit_replacement_parts(parts, &mut group_bytes, |part, range| {
            let bytes = &part.bytes[range];
            total = total.checked_add(bytes.len()).ok_or_else(exhausted)?;
            if part.ascii { return Ok(()); }
            let piece = JoinKind::of(bytes, part.multibyte);
            kind = kind.max(piece);
            if piece == JoinKind::Octets {
                if part.multibyte {
                    shrink += bytes.iter().filter(|&&b| b == 0xc0 || b == 0xc1).count();
                } else {
                    extra += bytes.iter().filter(|b| !b.is_ascii()).count();
                }
            }
            Ok(())
        })?;
        let size = if kind.multibyte() { total.checked_add(extra).ok_or_else(exhausted)? } else { total - shrink };
        let storage = if size <= data::INLINE_BYTES {
            data::StrBytes::new()
        } else {
            let mut vec = Vec::new();
            vec.try_reserve_exact(size).map_err(|_| exhausted())?;
            data::StrBytes::Heap(vec)
        };
        let mut out = PieceBuilder::with_storage(storage, kind.multibyte());
        self.visit_replacement_parts(parts, &mut group_bytes, |part, range| {
            out.append_slice(part.bytes, part.multibyte, part.properties, range);
            Ok(())
        })?;
        Ok(out.finish(self))
    }

    /// Resolve backreferences in NEWTEXT using byte-level `memchr` scanning.
    /// Returns whether any non-empty literal slice of NEWTEXT was emitted.
    fn string_substitutions(&mut self, newtext: Value, matched: Part, parts: &mut Vec<Part>) -> std::result::Result<bool, Fault> {
        let (mut last, mut scan, mut used) = (0usize, 0usize, false);
        let mut steps = Steps::default();
        loop {
            if steps.tick() { self.native_poll()?; }
            let bytes = self.vm.str_view(newtext).ok_or_else(|| Fault::Wrong("stringp", newtext))?.bytes;
            let Some(rel) = memchr::memchr(b'\\', &bytes[scan..]) else {
                if last < bytes.len() {
                    parts.push(Part::Bytes(newtext, last, bytes.len()));
                    used = true;
                }
                return Ok(used);
            };
            let escape = scan + rel;
            let Some(&next) = bytes.get(escape + 1) else { return Err(self.formatted_error(INVALID_BACKSLASH)); };
            match next {
                b'?' => { scan = escape + 2; continue; }
                b'\\' => { parts.push(Part::Bytes(newtext, last, escape + 1)); used = true; }
                b'&' => {
                    if last < escape { parts.push(Part::Bytes(newtext, last, escape)); used = true; }
                    parts.push(matched);
                }
                b'1'..=b'9' => {
                    if last < escape { parts.push(Part::Bytes(newtext, last, escape)); used = true; }
                    let idx = next - b'0';
                    if let Some(&(start, end)) = self.vm.mutator.regexp.groups.get(usize::from(idx)).and_then(Option::as_ref) {
                        parts.push(Part::Group(matched.value(), idx, start, end));
                    }
                }
                _ => return Err(self.formatted_error(INVALID_BACKSLASH)),
            }
            last = escape + 2;
            scan = escape + 2;
        }
    }
}

#[cfg(test)]
mod replace_match_tests {
    use super::{Fault, Leaf};
    use crate::{QuitSignal, Value, Vm, data};

    #[test]
    fn replace_match_exact_sizing_backrefs_props_case_errors_and_quit() {
        let mut vm = Vm::new();
        // Repeated out-of-order captures, unmatched group, \?, \\, and multibyte properties.
        let out = vm.eval_source_raw(
            r#"(let ((s (copy-sequence "aéλΩz")) (r (copy-sequence "\\3-\\1-\\9-\\2-\\1-\\\\-\\?")))
                 (put-text-property 1 2 'p 'e s)
                 (put-text-property 2 3 'p 'l s)
                 (put-text-property 3 4 'p 'o s)
                 (string-match "\\(é\\)\\(λ\\)\\(Ω\\)" s)
                 (let ((res (replace-match r t nil s)))
                   (list (substring-no-properties res)
                         (get-text-property 1 'p res)
                         (get-text-property 3 'p res)
                         (get-text-property 6 'p res))))"#,
        ).unwrap();
        assert_eq!(vm.display(out).unwrap(), "(\"aΩ-é--λ-é-\\\\-\\\\?z\" o e l)");
        // Checked exact sizing: 20KB multibyte string with 2000 \& backrefs must not over-allocate.
        let big = vm.eval_source_raw(
            r#"(let ((s (make-string 10000 ?é)) (r (apply #'concat (make-list 2000 "\\&"))))
                 (string-match "é" s 5000)
                 (replace-match r t nil s))"#,
        ).unwrap();
        let data::Object::String(bs) = vm.object(big).unwrap() else { panic!("expected String") };
        assert_eq!(bs.bytes().len(), 23_998);
        assert!(bs.storage_bytes(true) < 32_768, "over-allocated: {}", bs.storage_bytes(true));
        // Widening a replacement keeps properties on the right characters.
        let errs = vm.eval_source_raw(
            r#"(list
                 (progn (string-match "a" "éa")
                   (let* ((r (propertize (unibyte-string 233) 'p 'raw))
                          (s (replace-match r t t "éa")))
                     (list (aref s 1) (get-text-property 1 'p s))))
                 (progn (string-match "a" "a") (condition-case e (replace-match "\\" t nil "a") (error (car e))))
                 (progn (string-match "XX" "XX") (replace-match "ßﬃ" nil t "XX")))"#,
        ).unwrap();
        assert_eq!(vm.display(errs).unwrap(), "((4194281 raw) error \"SSFFI\")");
        // Quit polling interrupts huge backreference expansion.
        let signal = std::sync::Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let src = vm.eval_source_raw(r#"(progn (string-match "a" "ab") "ab")"#).unwrap();
        let rep = vm.eval_source_raw(r#"(apply #'concat (make-list 20000 "\\&"))"#).unwrap();
        let quit = vm.eval_source_raw("'quit").unwrap();
        assert!(signal.interrupt());
        let outcome = Leaf::new(&mut vm).replace_match(rep, Value::TRUE, Value::NIL, src, Value::NIL);
        assert!(matches!(outcome, Err(Fault::Signal(cond, _)) if cond == quit));
    }
}
