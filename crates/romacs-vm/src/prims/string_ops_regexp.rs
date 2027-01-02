//! Native `replace-regexp-in-string` core (`romacs--replace-regexp-in-string`)
//! behind `lisp/elisp/subr.el`.
use super::concat::JoinKind;
use super::string_ops::{
    PieceBuilder, char_to_byte, find_literal_matches, is_plain_ascii_literal, run_string_match,
    slice_bytes,
};
use super::{Fault, Leaf, Out, Value};
use crate::lstring::{BYTE8_OFFSET, StrView};
use crate::quit::{KERNEL_CHUNK, Steps};
use std::ops::Range;

const INVALID_BACKSLASH: &str = "Invalid use of `\\' in replacement text";

#[derive(Clone, Copy)]
enum RepPiece {
    Literal(usize, usize),
    Whole,
    Group(usize),
}

fn invalid_backslash_fault(cx: &mut Leaf<'_>) -> Fault {
    let template = cx.string(INVALID_BACKSLASH);
    match cx.format_message(template, &[]) {
        Ok(text) => {
            let data = cx.cons(text, Value::NIL);
            Fault::Signal(cx.intern("error"), data)
        }
        Err(fault) => fault,
    }
}

fn parse_rep_template(cx: &mut Leaf<'_>, rep: Value) -> Result<Vec<RepPiece>, Fault> {
    let bytes = cx.string_ref(rep).ok_or_else(|| Fault::Wrong("stringp", rep))?.bytes.to_vec();
    let mut pieces = Vec::new();
    let mut last = 0usize;
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] != b'\\' { i += 1; continue; }
        let Some(&next) = bytes.get(i + 1) else { return Err(invalid_backslash_fault(cx)); };
        match next {
            b'?' => { i += 2; }
            b'\\' => {
                pieces.push(RepPiece::Literal(last, i + 1));
                i += 2;
                last = i;
            }
            b'&' => {
                if last < i { pieces.push(RepPiece::Literal(last, i)); }
                pieces.push(RepPiece::Whole);
                i += 2;
                last = i;
            }
            b'1'..=b'9' => {
                if last < i { pieces.push(RepPiece::Literal(last, i)); }
                pieces.push(RepPiece::Group(usize::from(next - b'0')));
                i += 2;
                last = i;
            }
            _ => return Err(invalid_backslash_fault(cx)),
        }
    }
    if last < bytes.len() { pieces.push(RepPiece::Literal(last, bytes.len())); }
    Ok(pieces)
}

struct CaseClassifier {
    // Bit 0: word syntax; Bit 1: uppercase; Bit 2: lowercase.
    ascii: [u8; 128],
}

impl CaseClassifier {
    fn new(cx: &mut Leaf<'_>) -> Result<Self, Fault> {
        let codes: Vec<u32> = (0u32..128).collect();
        let defaults: Vec<u8> = codes.iter().map(|&c| {
            match romacs_regex::standard_syntax_class_for_code(c) {
                romacs_regex::SyntaxClass::Word => 1,
                romacs_regex::SyntaxClass::Symbol => 2,
                _ => 0,
            }
        }).collect();
        let words = cx.casing_word_flags(&codes, &defaults)?;
        let downcased = cx.case_mapping_characters(&codes, true)?;
        let upcased = cx.case_mapping_characters(&codes, false)?;
        let mut ascii = [0u8; 128];
        for i in 0..128 {
            let c = u32::try_from(i).unwrap_or(0);
            let mut bits = u8::from(words[i]);
            if downcased[i] != c { bits |= 2; }
            if upcased[i] != c { bits |= 4; }
            ascii[i] = bits;
        }
        Ok(Self { ascii })
    }

    fn classify_ascii(&self, bytes: &[u8]) -> u8 {
        let mut prev_word = (self.ascii[usize::from(b'\n')] & 1) != 0;
        let (mut lowercase, mut uppercase, mut multiletter, mut nonupper_init) = (false, false, false, false);
        for &b in bytes {
            let bits = self.ascii[usize::from(b)];
            let upper = (bits & 2) != 0;
            if !upper && (bits & 4) != 0 {
                lowercase = true;
                if prev_word { multiletter = true; } else { nonupper_init = true; }
            } else if upper {
                uppercase = true;
                if prev_word { multiletter = true; }
            } else if !prev_word {
                nonupper_init = true;
            }
            prev_word = (bits & 1) != 0;
        }
        if !lowercase && multiletter { 1 }
        else if !nonupper_init && multiletter { 2 }
        else { u8::from(!nonupper_init && uppercase) }
    }

    fn classify_direct(cx: &mut Leaf<'_>, bytes: &[u8], multibyte: bool) -> Result<u8, Fault> {
        if bytes.is_empty() { return Ok(0); }
        let matched: Vec<u32> = StrView { bytes, chars: 0, multibyte }.chars().collect();
        let mut raw_codes = Vec::with_capacity(matched.len() + 1);
        raw_codes.push(u32::from(b'\n'));
        raw_codes.extend_from_slice(&matched);
        let defaults: Vec<u8> = raw_codes.iter().map(|&c| {
            match romacs_regex::standard_syntax_class_for_code(c) {
                romacs_regex::SyntaxClass::Word => 1,
                romacs_regex::SyntaxClass::Symbol => 2,
                _ => 0,
            }
        }).collect();
        let words = cx.casing_word_flags(&raw_codes, &defaults)?;
        let mapped: Vec<u32> = matched.iter().map(|&c| {
            if !multibyte && c >= 128 { c + BYTE8_OFFSET } else { c }
        }).collect();
        let (downcased, upcased) = (cx.case_mapping_characters(&mapped, true)?, cx.case_mapping_characters(&mapped, false)?);
        let (mut lowercase, mut uppercase, mut multiletter, mut nonupper_init) = (false, false, false, false);
        for (i, &code) in mapped.iter().enumerate() {
            let prev_word = words[i];
            let upper = downcased[i] != code;
            if !upper && upcased[i] != code {
                lowercase = true;
                if prev_word { multiletter = true; } else { nonupper_init = true; }
            } else if upper {
                uppercase = true;
                if prev_word { multiletter = true; }
            } else if !prev_word {
                nonupper_init = true;
            }
        }
        Ok(if !lowercase && multiletter { 1 }
           else if !nonupper_init && multiletter { 2 }
           else { u8::from(!nonupper_init && uppercase) })
    }

    fn classify(&self, cx: &mut Leaf<'_>, bytes: &[u8], multibyte: bool) -> Result<u8, Fault> {
        if bytes.is_ascii() { return Ok(self.classify_ascii(bytes)); }
        Self::classify_direct(cx, bytes, multibyte)
    }
}

const CASE_TABLE_THRESHOLD: u8 = 4;

// Allocate on the first nonempty piece. JoinKind only increases, so a
// prefix is converted at most once to octets and once back to text.
struct Output {
    kind: JoinKind,
    capacity: usize,
    builder: Option<PieceBuilder>,
}

impl Output {
    fn new(capacity: usize, kind: JoinKind) -> Self {
        Self {
            kind,
            capacity,
            builder: None,
        }
    }

    fn builder(&mut self) -> &mut PieceBuilder {
        self.builder
            .get_or_insert_with(|| PieceBuilder::new(self.capacity, self.kind.multibyte()))
    }

    fn finish(self, cx: &mut Leaf<'_>) -> Value {
        self.builder
            .unwrap_or_else(|| PieceBuilder::new(0, self.kind.multibyte()))
            .finish(cx)
    }

    fn append_value(&mut self, cx: &mut Leaf<'_>, value: Value) -> Result<(), Fault> {
        let view = cx
            .string_ref(value)
            .ok_or_else(|| Fault::Wrong("stringp", value))?;
        let len = view.bytes.len();
        // prepare_on_first_match already counted empty literal text.
        if len == 0 {
            return Ok(());
        }
        if len <= KERNEL_CHUNK
            && (self.kind == JoinKind::Text
                || JoinKind::of(view.bytes, view.multibyte) <= self.kind)
        {
            return self.builder().append_value(cx, value);
        }
        self.append(cx, value, 0..len)
    }

    fn append(
        &mut self,
        cx: &mut Leaf<'_>,
        value: Value,
        range: Range<usize>,
    ) -> Result<(), Fault> {
        let mut at = range.start;
        while at < range.end {
            let part = cx
                .concat_part(value)
                .ok_or_else(|| Fault::Wrong("stringp", value))?;
            let bytes = crate::lstring::byte_parts(
                &part.bytes[at..range.end],
                part.multibyte,
                KERNEL_CHUNK,
            )
            .next()
            .unwrap_or_default();
            let next = at + bytes.len();
            if self.kind != JoinKind::Text {
                let previous = self.kind;
                self.kind = previous.max(JoinKind::of(bytes, part.multibyte));
                if previous.multibyte() != self.kind.multibyte()
                    && let Some(prefix) = self.builder.take()
                {
                    let prefix = prefix.finish(cx);
                    self.append_value(cx, prefix)?;
                    continue;
                }
            }
            self.builder()
                .append_slice(part.bytes, part.multibyte, part.properties, at..next);
            at = next;
            if at < range.end {
                cx.native_poll()?;
            }
        }
        Ok(())
    }
}

struct ReplaceState {
    string: Value,
    rep: Value,
    in_multibyte: bool,
    rep_multibyte: bool,
    in_bytes_len: usize,
    in_plain: bool,
    literal: bool,
    fixedcase: bool,
    need_case: bool,
    case_hits: u8,
    template: Option<Vec<RepPiece>>,
    classifier: Option<CaseClassifier>,
    cached_up: Option<Value>,
    cached_init: Option<Value>,
}

impl ReplaceState {
    fn prepare_on_first_match(&mut self, cx: &mut Leaf<'_>) -> Result<JoinKind, Fault> {
        let rep_has_bs = cx.string_ref(self.rep).is_some_and(|v| v.bytes.contains(&b'\\'));
        let rep_contributes = if !self.literal && rep_has_bs {
            let tpl = parse_rep_template(cx, self.rep)?;
            let has_lit = tpl.iter().any(|p| matches!(p, RepPiece::Literal(a, b) if a < b));
            self.template = Some(tpl);
            self.rep_multibyte && has_lit
        } else {
            self.literal = true;
            self.rep_multibyte
        };
        self.need_case = !self.fixedcase && cx.string_ref(self.rep).is_some_and(|v| v.chars != 0);
        // As in replace-match, empty slices count only for an all-ASCII result.
        Ok(JoinKind::ascii(self.in_multibyte).max(JoinKind::ascii(rep_contributes)))
    }

    fn case_action_for(&mut self, cx: &mut Leaf<'_>, sub_bytes: Range<usize>) -> Result<u8, Fault> {
        if !self.need_case { return Ok(0); }
        let slice = cx.string_ref(self.string)
            .ok_or_else(|| Fault::Wrong("stringp", self.string))?
            .bytes[sub_bytes].to_vec();
        if let Some(ref cls) = self.classifier {
            return cls.classify(cx, &slice, self.in_multibyte);
        }
        if self.case_hits < CASE_TABLE_THRESHOLD {
            self.case_hits += 1;
            return CaseClassifier::classify_direct(cx, &slice, self.in_multibyte);
        }
        if slice.is_ascii() {
            let cls = CaseClassifier::new(cx)?;
            let action = cls.classify_ascii(&slice);
            self.classifier = Some(cls);
            return Ok(action);
        }
        CaseClassifier::classify_direct(cx, &slice, self.in_multibyte)
    }

    fn emit_literal_cased(
        &mut self,
        cx: &mut Leaf<'_>,
        out: &mut Output,
        action: u8,
    ) -> Result<(), Fault> {
        let cache = match action {
            1 => &mut self.cached_up,
            2 => &mut self.cached_init,
            _ => return out.append_value(cx, self.rep),
        };
        if let Some(value) = *cache {
            return out.append_value(cx, value);
        }
        // Like replace-match, case a byte8-only middle as octets.
        let mut middle = self.rep;
        if self.rep_multibyte {
            let part = cx
                .concat_part(self.rep)
                .ok_or_else(|| Fault::Wrong("stringp", self.rep))?;
            if !part.utf8 {
                let mut normalized = Output::new(part.chars, JoinKind::AsciiText);
                normalized.append_value(cx, self.rep)?;
                middle = normalized.finish(cx);
            }
        }
        let value = case_middle(cx, middle, action)?;
        *cache = Some(value);
        out.append_value(cx, value)
    }

    fn emit_template_pieces(
        &self,
        cx: &mut Leaf<'_>,
        dst: &mut Output,
        sub_bytes: &Range<usize>,
        groups: &[Option<(usize, usize)>],
    ) -> Result<(), Fault> {
        let Some(ref tpl) = self.template else { return Ok(()); };
        let mut steps = Steps::default();
        for &piece in tpl {
            if steps.tick() { cx.native_poll()?; }
            match piece {
                RepPiece::Literal(a, b) => dst.append(cx, self.rep, a..b)?,
                RepPiece::Whole => dst.append(cx, self.string, sub_bytes.clone())?,
                RepPiece::Group(n) => {
                    if let Some(&(ga, gb)) = groups.get(n).and_then(Option::as_ref) {
                        let ba = char_to_byte(cx, self.string, ga, self.in_bytes_len, self.in_plain);
                        let bb = char_to_byte(cx, self.string, gb, self.in_bytes_len, self.in_plain);
                        dst.append(cx, self.string, ba..bb)?;
                    }
                }
            }
        }
        Ok(())
    }

    fn emit_replacement(
        &mut self,
        cx: &mut Leaf<'_>,
        out: &mut Output,
        sub_bytes: Range<usize>,
        groups: &[Option<(usize, usize)>],
    ) -> Result<(), Fault> {
        let action = self.case_action_for(cx, sub_bytes.clone())?;
        if self.literal {
            return self.emit_literal_cased(cx, out, action);
        }
        if action == 0 {
            return self.emit_template_pieces(cx, out, &sub_bytes, groups);
        }
        let mut mid = Output::new(32, JoinKind::Ascii);
        self.emit_template_pieces(cx, &mut mid, &sub_bytes, groups)?;
        let mid_val = mid.finish(cx);
        let cased = case_middle(cx, mid_val, action)?;
        out.append_value(cx, cased)
    }
}

fn case_middle(cx: &mut Leaf<'_>, middle: Value, action: u8) -> Out {
    if action == 1 { cx.case_convert(middle, false) }
    else { super::capitalize::capitalized(cx, middle, true) }
}

fn resolve_subexp(cx: &mut Leaf<'_>, subexp: Value) -> Result<(usize, usize), Fault> {
    let count = cx.vm_mut().mutator.regexp.groups.len();
    let sub = if subexp == Value::NIL {
        0
    } else {
        let n = cx.bigint_value(subexp).ok_or_else(|| Fault::Wrong("integerp", subexp))?;
        let last = Value::integer(count.saturating_sub(1)).map_err(Fault::Error)?;
        usize::try_from(n).ok().filter(|&i| i < count)
            .ok_or_else(|| Fault::Range3(subexp, Value::expect_fixnum(0), last))?
    };
    let Some(range) = cx.match_group(sub) else {
        let cond = cx.intern("error");
        let msg = cx.string("replace-match subexpression does not exist");
        let data = cx.list(&[msg, subexp]);
        return Err(Fault::Signal(cond, data));
    };
    Ok(range)
}

fn replace_regexp_literal(
    cx: &mut Leaf<'_>,
    state: &mut ReplaceState,
    pat_bytes: &[u8],
    start_char: usize,
) -> Out {
    let start_byte = char_to_byte(cx, state.string, start_char, state.in_bytes_len, state.in_plain);
    let matches = find_literal_matches(cx, state.string, pat_bytes, start_byte)?;
    if matches.is_empty() {
        return slice_bytes(cx, state.string, start_byte..state.in_bytes_len);
    }
    let kind = state.prepare_on_first_match(cx)?;
    let mut out = Output::new(state.in_bytes_len - start_byte, kind);
    let pat_len = pat_bytes.len();
    let mut cur = start_byte;
    let mut steps = Steps::default();
    for at in matches {
        if steps.tick() { cx.native_poll()?; }
        out.append(cx, state.string, cur..at)?;
        state.emit_replacement(cx, &mut out, at..at + pat_len, &[])?;
        cur = at + pat_len;
    }
    out.append(cx, state.string, cur..state.in_bytes_len)?;
    Ok(out.finish(cx))
}

fn replace_regexp_general(
    cx: &mut Leaf<'_>,
    state: &mut ReplaceState,
    regexp: Value,
    subexp: Value,
    start_char: usize,
    len: usize,
) -> Out {
    let mut cur = start_char;
    let mut out: Option<Output> = None;
    let mut steps = Steps::default();
    while cur < len {
        if steps.tick() { cx.native_poll()?; }
        let Some((mb, me)) = run_string_match(cx, regexp, state.string, cur)? else { break };
        let me_adv = if me == mb { (mb + 1).min(len) } else { me };
        let (sub_start, sub_end) = resolve_subexp(cx, subexp)?;
        let builder = if let Some(b) = out.as_mut() {
            b
        } else {
            let kind = state.prepare_on_first_match(cx)?;
            out.insert(Output::new(state.in_bytes_len, kind))
        };
        let cur_b = char_to_byte(cx, state.string, cur, state.in_bytes_len, state.in_plain);
        let sub_a = char_to_byte(cx, state.string, sub_start, state.in_bytes_len, state.in_plain);
        let sub_b = char_to_byte(cx, state.string, sub_end, state.in_bytes_len, state.in_plain);
        let adv_b = char_to_byte(cx, state.string, me_adv, state.in_bytes_len, state.in_plain);
        builder.append(cx, state.string, cur_b..sub_a)?;
        let groups = if state.literal { Vec::new() } else { cx.vm_mut().mutator.regexp.groups.clone() };
        state.emit_replacement(cx, builder, sub_a..sub_b, &groups)?;
        builder.append(cx, state.string, sub_b..adv_b)?;
        cur = me_adv;
    }
    let Some(mut output) = out else {
        return cx.substring(state.string, Value::expect_fixnum(start_char), Value::expect_fixnum(len));
    };
    let cur_b = char_to_byte(cx, state.string, cur, state.in_bytes_len, state.in_plain);
    output.append(cx, state.string, cur_b..state.in_bytes_len)?;
    Ok(output.finish(cx))
}

fn normalize_replace_start(string: Value, start: Value, len: usize) -> Result<usize, Fault> {
    if start == Value::NIL { return Ok(0); }
    let n = start.integer_value().ok_or_else(|| Fault::Wrong("integerp", start))?;
    if n < 0 {
        let adjusted = i64::try_from(len).map_err(|_| Fault::Range(string, start))? + n;
        usize::try_from(adjusted).map_err(|_| Fault::Range(string, start))
    } else {
        let idx = usize::try_from(n).map_err(|_| Fault::Range3(string, start, Value::expect_fixnum(len)))?;
        if idx > len { return Err(Fault::Range3(string, start, Value::expect_fixnum(len))); }
        Ok(idx)
    }
}

// Replace all matches for REGEXP with string REP in STRING.
// Native core of `replace-regexp-in-string' (subr.el) when REP is a string:
// saves and restores match data even on error or quit.
defsubr! { name = "romacs--replace-regexp-in-string", gnu = "romacs:string-ops", effect = Global,
#[expect(clippy::too_many_arguments, reason = "a fixed-arity primitive: its parameters are its Lisp arguments")]
fn romacs_replace_regexp_in_string(
    cx, regexp: Value, rep: Value, string: Value;
    optional fixedcase: Value, literal: Value, subexp: Value, start: Value
) {
    let (len, in_multibyte, in_bytes_len, in_plain) = {
        let v = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
        (v.chars, v.multibyte, v.bytes.len(), !v.multibyte || v.bytes.len() == v.chars)
    };
    let (_, rep_multibyte) = cx.string_shape(rep)?;
    let start_char = normalize_replace_start(string, start, len)?;
    if start_char == len {
        return Ok(cx.make_string(Vec::new(), in_multibyte));
    }
    let match_buf_slot = cx.vm_mut().slot("#:vm2-match-buffer");
    let saved_buf = cx.vm_mut().var(match_buf_slot);
    let saved_id = cx.match_data_save(saved_buf)?;
    let inhibit_slot = cx.vm_mut().slot("inhibit-changing-match-data");
    let saved_inhibit = cx.vm_mut().var(inhibit_slot);
    if saved_inhibit != Value::NIL { cx.vm_mut().set_var(inhibit_slot, Value::NIL); }
    let mut state = ReplaceState {
        string, rep, in_multibyte, rep_multibyte, in_bytes_len, in_plain,
        literal: literal != Value::NIL, fixedcase: fixedcase != Value::NIL,
        need_case: false, case_hits: 0,
        template: None, classifier: None, cached_up: None, cached_init: None,
    };
    let result = cx.quittable(|cx| {
        if subexp == Value::NIL && is_plain_ascii_literal(cx, regexp)? {
            let pat = cx.string_ref(regexp).ok_or_else(|| Fault::Wrong("stringp", regexp))?.bytes.to_vec();
            replace_regexp_literal(cx, &mut state, &pat, start_char)
        } else {
            replace_regexp_general(cx, &mut state, regexp, subexp, start_char, len)
        }
    });
    if saved_inhibit != Value::NIL { cx.vm_mut().set_var(inhibit_slot, saved_inhibit); }
    let restore = cx.match_data_restore(saved_id, saved_buf);
    match result {
        Ok(val) => { restore?; Ok(val) }
        Err(err) => { let _ = restore; Err(err) }
    }
}}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Vm;
    use std::sync::Arc;

    fn eval(source: &str) -> String {
        eval_in(&mut Vm::new(), source)
    }

    fn eval_in(vm: &mut Vm, source: &str) -> String {
        vm.set_collection_floor(1);
        let value = vm
            .eval_source_raw(&format!("(prin1-to-string {source})"))
            .expect("eval");
        let Ok(text) = crate::prim::Leaf::new(vm).string_text(value) else {
            panic!("printed string")
        };
        text
    }

    #[test]
    fn regexp_join_matrix_agrees_with_replace_match() {
        let mut vm = Vm::new();
        for subject in [
            "(unibyte-string 65 255 195 169)",
            r#"(string-to-multibyte "Ab")"#,
            r#""Aα""#,
            "(string 65 #x3fffff)",
        ] {
            for rep in [
                "(unibyte-string 98)",
                r#"(string-to-multibyte "b")"#,
                "(unibyte-string 255)",
                r#""é""#,
                r#""ß""#,
            ] {
                for (suffix, flags) in [
                    ("(unibyte-string)", "t t"),
                    (r#""\\&""#, "t nil"),
                    (r#""\\1""#, "t nil"),
                    ("(unibyte-string)", "nil t"),
                    (r#""\\1""#, "nil nil"),
                ] {
                    let form = format!(
                        r#"(let* ((s {subject})
                               (r (concat {rep} {suffix}))
                               (re "\\(A\\)")
                               (x (romacs--replace-regexp-in-string re r s {flags}))
                               (hit (substring s 0 1))
                               (y (progn (string-match re hit)
                                         (concat (replace-match r {flags} hit)
                                                 (substring s 1)))))
                          (list (eq (multibyte-string-p x) (multibyte-string-p y))
                                (equal (vconcat x) (vconcat y))))"#
                    );
                    assert_eq!(eval_in(&mut vm, &form), "(t t)", "{form}");
                }
            }
        }
    }

    #[test]
    fn regexp_join_captures_and_case_across_matches() {
        assert_eq!(
            eval(
                r#"(let* ((s (unibyte-string 65 255 65 195 169))
                          (r (string-to-multibyte "b\\1"))
                          (x (romacs--replace-regexp-in-string "A\\(.\\)" r s))
                          (y (romacs--replace-regexp-in-string "A." "x" s t t))
                          (v (romacs--replace-regexp-in-string "A" "ß" (unibyte-string 255 65)))
                          (w (romacs--replace-regexp-in-string "α" (unibyte-string 255) "αα" t t))
                          (z (romacs--replace-regexp-in-string
                              "\\(.\\)" (string-to-multibyte "x\\&") "aα" t)))
                     (list (multibyte-string-p x) (vconcat x)
                           (multibyte-string-p y) (vconcat y)
                           (multibyte-string-p v) (vconcat v)
                           (multibyte-string-p w) (vconcat w)
                           (multibyte-string-p z) (vconcat z)))"#
            ),
            "(nil [66 255 66 195 169] nil [120 120 169] nil [255 83 83] nil [255 255] t [120 97 120 945])"
        );
    }

    #[test]
    fn regexp_join_late_pieces_and_properties() {
        assert_eq!(
            eval(
                r#"(let* ((s (unibyte-string 13 10 13 10 255))
                          (r (string-to-multibyte "\n"))
                          (x (romacs--replace-regexp-in-string "\r\n" r s t t))
                          (z (unibyte-string 255 97))
                          (q (copy-sequence "é")))
                     (put-text-property 0 1 'face 'bold z)
                     (put-text-property 0 1 'face 'italic q)
                     (let ((y (romacs--replace-regexp-in-string "a" q z t t)))
                       (list (multibyte-string-p x) (vconcat x)
                             (multibyte-string-p y) (vconcat y)
                             (get-text-property 0 'face y) (get-text-property 1 'face y))))"#
            ),
            "(nil [10 10 255] t [4194303 233] bold italic)"
        );
    }

    #[test]
    fn regexp_join_no_match_returns_fresh_strings() {
        for pattern in ["!", "[x]"] {
            for subject in [
                "(unibyte-string 97 255)",
                r#"(string-to-multibyte "abc")"#,
                r#""""#,
                r#"(string-to-multibyte "")"#,
            ] {
                let form = format!(
                    r#"(let* ((s {subject})
                              (x (romacs--replace-regexp-in-string "{pattern}" "r" s)))
                         (put-text-property 0 (length x) 'face 'bold x)
                         (list (equal s x) (eq s x)
                               (eq (multibyte-string-p s) (multibyte-string-p x))
                               (if (> (length x) 0) (get-text-property 0 'face s))
                               (if (> (length x) 0)
                                   (eq (get-text-property 0 'face x) 'bold)
                                 t)))"#
                );
                assert_eq!(eval(&form), "(t nil t nil t)", "{form}");
            }
        }
    }

    #[test]
    fn regexp_join_cased_byte8_literal_and_empty_text() {
        assert_eq!(
            eval(
                r#"(let ((r (string 98 #x3fffff))
                         (empty (string-to-multibyte "")))
                     (put-text-property 1 2 'face 'bold r)
                     (let ((x (romacs--replace-regexp-in-string "A" r "A" nil t))
                           (y (romacs--replace-regexp-in-string "a" empty (unibyte-string 97))))
                       (list (multibyte-string-p r) (multibyte-string-p x)
                             (vconcat x) (get-text-property 1 'face x)
                             (multibyte-string-p y) (length y))))"#
            ),
            "(t nil [66 255] bold t 0)"
        );
    }

    #[test]
    fn regexp_join_chunked_prefix_changes_kind_twice() {
        let form = format!(
            r#"(let* ((n {KERNEL_CHUNK})
                      (end (+ n n 1))
                      (s (concat (make-string end 97 t) (string #x3fffff) "α")))
                 (put-text-property (1- n) (1+ n) 'face 'bold s)
                 (put-text-property end (1+ end) 'face 'italic s)
                 (let ((x (romacs--replace-regexp-in-string "α" "é" s t t)))
                   (list (multibyte-string-p x) (= (length x) (+ end 2))
                         (vconcat (substring x (1- end)))
                         (get-text-property (- n 2) 'face x)
                         (get-text-property (1- n) 'face x)
                         (get-text-property n 'face x)
                         (get-text-property (1+ n) 'face x)
                         (get-text-property end 'face x)
                         (get-text-property (1+ end) 'face x))))"#
        );
        assert_eq!(
            eval(&form),
            "(t t [97 4194303 233] nil bold bold nil italic nil)"
        );
    }

    #[test]
    fn replace_regexp_in_string_empty_start_case_subexp_and_save_match_data() {
        assert_eq!(
            eval(r#"(progn
                      (string-match "k" "xkz")
                      (list
                       (romacs--replace-regexp-in-string "" "x" "ab")
                       (romacs--replace-regexp-in-string "a" "X" "ababa" nil nil nil 2)
                       (romacs--replace-regexp-in-string "[" "X" "abc" nil nil nil 3)
                       (condition-case e (romacs--replace-regexp-in-string "a" "X" "abc" nil nil nil 4) (error e))
                       (romacs--replace-regexp-in-string "\\(foo\\).*\\'" "bar" " foo foo" nil nil 1)
                       (romacs--replace-regexp-in-string "foo" "bar" "FOO Foo foo")
                       (romacs--replace-regexp-in-string "\\(a\\)b" "<\\&-\\1-\\\\>" "zab!" t nil)
                       (condition-case e (romacs--replace-regexp-in-string "a" "\\x" "a") (error (car e)))
                       (match-data t)))"#),
            r#"("xaxb" "XbX" "" (args-out-of-range "abc" 4 3) " bar foo" "BAR Bar bar" "z<ab-a-\\>!" error (1 2))"#
        );
    }

    #[test]
    fn one_hit_default_replace_regexp_defers_case_table_until_threshold() {
        let mut vm = Vm::new();
        let mut cx = crate::prim::Leaf::new(&mut vm);
        let string = cx.string("foo-bar baz");
        let rep = cx.string("_");
        let mut state = ReplaceState {
            string, rep, in_multibyte: false, rep_multibyte: false,
            in_bytes_len: 11, in_plain: true, literal: false, fixedcase: false,
            need_case: false, case_hits: 0, template: None, classifier: None,
            cached_up: None, cached_init: None,
        };
        assert!(matches!(state.prepare_on_first_match(&mut cx), Ok(JoinKind::Ascii)));
        assert!(state.classifier.is_none(), "must not build 128-entry CaseClassifier on match #1");
        assert!(matches!(state.case_action_for(&mut cx, 3..4), Ok(0)));
        assert!(state.classifier.is_none(), "1-hit default call must skip 128-entry table build");
        for _ in 0..CASE_TABLE_THRESHOLD {
            assert!(state.case_action_for(&mut cx, 0..3).is_ok());
        }
        assert!(state.classifier.is_some(), "repeated ASCII hits should lazily build CaseClassifier");
    }

    #[test]
    fn quit_reachable_in_large_replace_regexp() {
        let mut vm = Vm::new();
        let signal = Arc::new(crate::quit::QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let (re, rep, big) = {
            let mut cx = crate::prim::Leaf::new(&mut vm);
            (cx.string("a"), cx.string("b"), cx.string(&"a".repeat(200_000)))
        };
        let quit_sym = vm.intern("quit");
        assert!(signal.interrupt());
        let res = romacs_replace_regexp_in_string(
            &mut crate::prim::Leaf::new(&mut vm),
            re, rep, big, Value::NIL, Value::NIL, Value::NIL, Value::NIL,
        );
        assert!(matches!(res, Err(crate::prim::Fault::Signal(c, _)) if c == quit_sym), "expected quit directly from primitive loop");
    }
}
