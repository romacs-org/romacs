//! Native string operations (`string-replace`, `subst-char-in-string`,
//! `split-string`) and shared helpers for `string_ops_regexp`.
use super::{Fault, Leaf, Out, Value, concat::{JoinKind, append_byte8}};
use crate::data::{self, LispString, StrBytes, StringProperties};
use crate::lstring::{StrView, char_string};
use crate::quit::{KERNEL_CHUNK, POLL_STEPS, Steps};
use romacs_regex::emacs_char::{char_byte8_p, char_to_byte8, unibyte_to_char};
use std::borrow::Cow;
use std::ops::Range;

const DEFAULT_SPLIT_SEPARATORS: &[u8] = b"[ \x0c\t\n\r\x0b]+";

// --- Shared string / piece / regexp helpers ---

pub(in crate::prim) struct PieceBuilder {
    bytes: StrBytes,
    properties: StringProperties,
    multibyte: bool,
}

impl PieceBuilder {
    pub(super) fn new(capacity: usize, multibyte: bool) -> Self {
        Self::with_storage(StrBytes::with_capacity(capacity), multibyte)
    }

    pub(in crate::prim) fn with_storage(bytes: StrBytes, multibyte: bool) -> Self {
        Self { bytes, properties: StringProperties::default(), multibyte }
    }

    pub(in crate::prim) fn append_slice(
        &mut self, src_bytes: &[u8], src_multibyte: bool,
        src_props: Option<&StringProperties>, range: Range<usize>,
    ) {
        if range.is_empty() { return; }
        let at = self.bytes.len();
        let slice = &src_bytes[range.clone()];
        let props = src_props.filter(|p| !p.is_empty()).map(|p| p.slice(range));
        if self.multibyte == src_multibyte || slice.is_ascii() {
            self.bytes.extend_from_slice(slice);
            if let Some(props) = props { self.properties.append_at(at, &props); }
        } else if let Some(props) = props.filter(|p| !p.is_empty()) {
            let mut runs = Vec::new();
            let mut covered = 0;
            for (sub, set) in props.runs().iter(0..slice.len()) {
                covered = sub.end;
                let start = self.bytes.len();
                self.convert(&slice[sub]);
                runs.push((self.bytes.len() - start, set.clone()));
            }
            self.convert(&slice[covered..]);
            self.properties.append_runs_at(at, romacs_store::Runs::from_runs(runs), props.has_uninterned_key());
        } else {
            self.convert(slice);
        }
    }

    fn convert(&mut self, slice: &[u8]) {
        if self.multibyte {
            let mut encoded = [0; 5];
            for &byte in slice {
                let width = char_string(unibyte_to_char(byte), &mut encoded);
                self.bytes.extend_from_slice(&encoded[..width]);
            }
        } else {
            append_byte8(&mut self.bytes, slice);
        }
    }

    pub(super) fn append_value(&mut self, cx: &Leaf<'_>, value: Value) -> Result<(), Fault> {
        let view = cx.string_ref(value).ok_or_else(|| Fault::Wrong("stringp", value))?;
        let props = string_props(cx, value);
        self.append_slice(view.bytes, view.multibyte, props, 0..view.bytes.len());
        Ok(())
    }

    pub(in crate::prim) fn finish(self, cx: &mut Leaf<'_>) -> Value {
        let mut string = LispString::from_bytes(self.bytes, self.multibyte);
        let len = string.bytes().len();
        string.properties = self.properties.into_for_len(len);
        cx.concat_result(string)
    }
}

pub(super) fn string_props<'a>(cx: &'a Leaf<'_>, value: Value) -> Option<&'a StringProperties> {
    match cx.concat_part(value) {
        Some(part) => part.properties,
        None => None,
    }
}

fn clone_string_fresh(cx: &mut Leaf<'_>, string: Value) -> Out {
    let view = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
    let mut out = LispString::from_bytes(StrBytes::from_slice(view.bytes), view.multibyte);
    if let Some(props) = string_props(cx, string).filter(|p| !p.is_empty()) {
        out.properties = props.clone();
    }
    let object = cx.vm_mut().string_object(out);
    Ok(cx.vm_mut().allocate_object(object))
}

pub(super) fn slice_bytes(cx: &mut Leaf<'_>, string: Value, range: Range<usize>) -> Out {
    let view = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
    let mut out = LispString::from_bytes(StrBytes::from_slice(&view.bytes[range.clone()]), view.multibyte);
    if let Some(props) = string_props(cx, string).filter(|p| !p.is_empty()) {
        out.properties = props.slice(range);
    }
    let object = cx.vm_mut().string_object(out);
    Ok(cx.vm_mut().allocate_object(object))
}

fn bytes_to_chars(bytes: &[u8], multibyte: bool) -> usize {
    if !multibyte { return bytes.len(); }
    bytes.iter().filter(|&&b| b & 0xc0 != 0x80).count()
}

pub(super) fn char_to_byte(cx: &Leaf<'_>, string: Value, char_pos: usize, total_bytes: usize, plain: bool) -> usize {
    if plain { return char_pos; }
    cx.string_view_from(string, char_pos).map_or(total_bytes, |tail| total_bytes - tail.bytes.len())
}

fn regexp_escape_to_fault(
    cx: &mut Leaf<'_>,
    error: Option<String>,
    escape: Option<crate::threaded::Escape>,
) -> Fault {
    match escape {
        Some(crate::threaded::Escape::Signal(cond, data)) => Fault::Signal(cond, data),
        Some(other) => {
            cx.vm_mut().leave_escape(other);
            Fault::Escape
        }
        None => Fault::Error(error.unwrap_or_else(|| "regexp error".into())),
    }
}

pub(super) fn run_string_match(
    cx: &mut Leaf<'_>,
    pattern: Value,
    string: Value,
    start: usize,
) -> Result<Option<(usize, usize)>, Fault> {
    let from = Value::integer(start).map_err(Fault::Error)?;
    let vm = cx.vm_mut();
    vm.mutator.stack.enter_kernel(&[pattern, string, from]);
    let (mut error, mut escape) = (None, None);
    let found = vm.regexp_call(crate::Primitive::StringMatch, 0, 3, &mut error, &mut escape);
    vm.mutator.stack.leave_kernel();
    match found {
        Some(Value::NIL) => Ok(None),
        Some(_) => Ok(cx.match_group(0)),
        None => Err(regexp_escape_to_fault(cx, error, escape)),
    }
}

fn inhibit_match_data(cx: &mut Leaf<'_>) -> bool {
    let slot = cx.vm_mut().slot("inhibit-changing-match-data");
    cx.vm_mut().var(slot) != Value::NIL
}

fn publish_single_match(cx: &mut Leaf<'_>, string: Value, byte_start: usize, byte_end: usize) {
    if inhibit_match_data(cx) { return; }
    let Some(view) = cx.string_ref(string) else { return };
    let plain = !view.multibyte || view.bytes.len() == view.chars;
    let (a, b) = if plain {
        (byte_start, byte_end)
    } else {
        let a = bytes_to_chars(&view.bytes[..byte_start], true);
        let b = a + bytes_to_chars(&view.bytes[byte_start..byte_end], true);
        (a, b)
    };
    let vm = cx.vm_mut();
    vm.mutator.regexp.succeeded = true;
    vm.mutator.regexp.groups.clear();
    vm.mutator.regexp.groups.push(Some((a, b)));
    let slot = vm.slot("#:vm2-match-buffer");
    if vm.var(slot) != Value::NIL { vm.set_var(slot, Value::NIL); }
}

pub(super) fn is_plain_ascii_literal(cx: &mut Leaf<'_>, pattern: Value) -> Result<bool, Fault> {
    let Some(view) = cx.string_ref(pattern) else { return Ok(false); };
    let bytes = view.bytes;
    if bytes.is_empty() || !bytes.is_ascii() { return Ok(false); }
    if bytes.iter().any(|b| matches!(b, b'[' | b'*' | b'.' | b'\\' | b'?' | b'+' | b'^' | b'$')) {
        return Ok(false);
    }
    let has_space = bytes.contains(&b' ');
    let has_alpha = bytes.iter().any(u8::is_ascii_alphabetic);
    if has_space
        && let Some(sym) = cx.obarray_lookup("search-spaces-regexp")
        && cx.effective_cell(sym).is_ok_and(|v| cx.string_ref(v).is_some())
    {
        return Ok(false);
    }
    if has_alpha
        && let Some(sym) = cx.obarray_lookup("case-fold-search")
        && cx.effective_cell(sym).is_ok_and(|v| v != Value::NIL)
    {
        return Ok(false);
    }
    Ok(true)
}

fn find_pattern_in(haystack: &[u8], pattern: &[u8], finder: Option<&memchr::memmem::Finder<'_>>) -> Option<usize> {
    match pattern {
        [byte] => memchr::memchr(*byte, haystack),
        _ => match finder {
            Some(f) => f.find(haystack),
            None => memchr::memmem::find(haystack, pattern),
        },
    }
}

pub(super) fn find_literal_matches(
    cx: &mut Leaf<'_>,
    haystack_val: Value,
    pattern: &[u8],
    start_byte: usize,
) -> Result<Vec<usize>, Fault> {
    let pat_len = pattern.len();
    let finder = (pat_len > 1).then(|| memchr::memmem::Finder::new(pattern));
    let mut matches = Vec::new();
    let mut pos = start_byte;
    let total = cx.string_ref(haystack_val).ok_or_else(|| Fault::Wrong("stringp", haystack_val))?.bytes.len();
    let mut steps = Steps::default();
    while total.saturating_sub(pos) >= pat_len {
        let stop = cx.native_stop();
        let found_or_advance = {
            let bytes = cx.string_ref(haystack_val).ok_or_else(|| Fault::Wrong("stringp", haystack_val))?.bytes;
            let mut hit = None;
            loop {
                if bytes.len().saturating_sub(pos) < pat_len { break; }
                let end = pos.saturating_add(KERNEL_CHUNK).saturating_add(pat_len - 1).min(bytes.len());
                if let Some(rel) = find_pattern_in(&bytes[pos..end], pattern, finder.as_ref()) {
                    let at = pos + rel;
                    matches.push(at);
                    pos = at + pat_len;
                    if steps.tick() && stop.due() { hit = Some(true); break; }
                } else if end == bytes.len() {
                    pos = bytes.len();
                    break;
                } else {
                    pos = pos.saturating_add(KERNEL_CHUNK);
                    if stop.due() { hit = Some(true); break; }
                }
            }
            hit
        };
        if found_or_advance.is_some() { cx.native_poll()?; }
    }
    Ok(matches)
}

// --- 1. romacs--string-replace ---

fn reconcile_needle(from: StrView<'_>, in_multibyte: bool) -> Option<Cow<'_, [u8]>> {
    if in_multibyte && !from.multibyte && !from.bytes.is_ascii() {
        let mut pattern = Vec::with_capacity(from.bytes.len() * 2);
        for &byte in from.bytes {
            let code = unibyte_to_char(byte);
            let mut encoded = [0; 5];
            let width = char_string(code, &mut encoded);
            pattern.extend_from_slice(&encoded[..width]);
        }
        Some(Cow::Owned(pattern))
    } else if !in_multibyte && from.multibyte {
        let mut pattern = Vec::with_capacity(from.chars);
        for code in from.chars() {
            if code >= 128 && !char_byte8_p(code) { return None; }
            pattern.push(char_to_byte8(code));
        }
        Some(Cow::Owned(pattern))
    } else {
        Some(Cow::Borrowed(from.bytes))
    }
}

fn assemble_string_replace(
    cx: &mut Leaf<'_>, in_string: Value, to_string: Value, matches: &[usize], pat_len: usize,
) -> Out {
    let bad_input = || Fault::Wrong("stringp", in_string);
    let to = cx.string_ref(to_string).ok_or_else(|| Fault::Wrong("stringp", to_string))?;
    let src = cx.concat_part(in_string).ok_or_else(bad_input)?;
    let in_len = src.bytes.len();
    let retained = in_len - matches.len() * pat_len;
    let size = retained.saturating_add(matches.len().saturating_mul(to.bytes.len()));
    let mut kind = JoinKind::of(to.bytes, to.multibyte);
    if retained > 0 && src.ascii { kind = kind.max(JoinKind::ascii(src.multibyte)); }
    let scan = retained > 0 && !src.ascii;
    let mut start = 0;
    for (i, end) in matches.iter().copied().chain([in_len]).enumerate() {
        if !scan || kind == JoinKind::Text { break; }
        if i != 0 && i.is_multiple_of(POLL_STEPS as usize) { cx.native_poll()?; }
        if start < end {
            let part = cx.concat_part(in_string).ok_or_else(bad_input)?;
            kind = kind.max(JoinKind::of(&part.bytes[start..end], part.multibyte));
        }
        start = end + pat_len;
    }
    let mut out = PieceBuilder::new(size, kind.multibyte());
    let mut cursor = 0;
    for (i, chunk) in matches.chunks(POLL_STEPS as usize).enumerate() {
        if i != 0 { cx.native_poll()?; }
        let src = cx.concat_part(in_string).ok_or_else(bad_input)?;
        let dst = cx.concat_part(to_string).ok_or_else(|| Fault::Wrong("stringp", to_string))?;
        for &at in chunk {
            out.append_slice(src.bytes, src.multibyte, src.properties, cursor..at);
            out.append_slice(dst.bytes, dst.multibyte, dst.properties, 0..dst.bytes.len());
            cursor = at + pat_len;
        }
    }
    let src = cx.concat_part(in_string).ok_or_else(bad_input)?;
    out.append_slice(src.bytes, src.multibyte, src.properties, cursor..in_len);
    Ok(out.finish(cx))
}

// Replace every occurrence of FROM-STRING with TO-STRING in IN-STRING.
// Native core of `string-replace' (subr.el): preserves text properties,
// multibyte/unibyte rules, and returns IN-STRING `eq' on zero matches.
defsubr! { name = "romacs--string-replace", gnu = "romacs:string-ops", effect = Pure,
fn romacs_string_replace(cx, from_string: Value, to_string: Value, in_string: Value) {
    let from_view = cx.string_ref(from_string).ok_or_else(|| Fault::Wrong("stringp", from_string))?;
    if from_view.chars == 0 {
        let data = cx.cons(Value::expect_fixnum(0), Value::NIL);
        return Err(Fault::Signal(cx.intern("wrong-length-argument"), data));
    }
    let in_view = cx.string_ref(in_string).ok_or_else(|| Fault::Wrong("stringp", in_string))?;
    cx.string_ref(to_string).ok_or_else(|| Fault::Wrong("stringp", to_string))?;
    let Some(pattern) = reconcile_needle(from_view, in_view.multibyte) else {
        return Ok(in_string);
    };
    let pattern = pattern.into_owned();
    if pattern.len() > in_view.bytes.len() { return Ok(in_string); }
    cx.quittable(|cx| {
        let matches = find_literal_matches(cx, in_string, &pattern, 0)?;
        if matches.is_empty() { return Ok(in_string); }
        assemble_string_replace(cx, in_string, to_string, &matches, pattern.len())
    })
}}

// --- 2. romacs--subst-char-in-string ---

fn replace_bytes_in_slice(
    cx: &mut Leaf<'_>,
    dst: &mut Vec<u8>,
    src: &[u8],
    from_enc: &[u8],
    to_enc: &[u8],
    finder: Option<&memchr::memmem::Finder<'_>>,
) -> Result<(), Fault> {
    let mut at = 0;
    let mut steps = Steps::default();
    while at < src.len() {
        if steps.tick() { cx.native_poll()?; }
        let end = at.saturating_add(KERNEL_CHUNK).saturating_add(from_enc.len().saturating_sub(1)).min(src.len());
        if let Some(rel) = find_pattern_in(&src[at..end], from_enc, finder) {
            dst.extend_from_slice(&src[at..at + rel]);
            dst.extend_from_slice(to_enc);
            at += rel + from_enc.len();
        } else if end == src.len() {
            dst.extend_from_slice(&src[at..]);
            break;
        } else {
            let step = at.saturating_add(KERNEL_CHUNK);
            dst.extend_from_slice(&src[at..step]);
            at = step;
        }
    }
    Ok(())
}

fn emit_promoted_chunked(
    cx: &mut Leaf<'_>,
    out: &mut Vec<u8>,
    slice: &[u8],
    from_byte: u8,
    to_enc: &[u8],
) -> Result<(), Fault> {
    for (idx, chunk) in slice.chunks(KERNEL_CHUNK).enumerate() {
        if idx > 0 { cx.native_poll()?; }
        for &b in chunk {
            if b == from_byte {
                out.extend_from_slice(to_enc);
            } else if b < 128 {
                out.push(b);
            } else {
                crate::text::append_multibyte_octets(out, &[b]);
            }
        }
    }
    Ok(())
}

fn subst_unibyte_promote(cx: &mut Leaf<'_>, string: Value, from_byte: u8, to_code: u32) -> Out {
    let mut to_buf = [0u8; 5];
    let to_len = char_string(to_code, &mut to_buf);
    let to_enc = &to_buf[..to_len];
    let src_bytes = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?.bytes.to_vec();
    let src_props = string_props(cx, string).filter(|p| !p.is_empty()).cloned();
    let mut bytes = Vec::with_capacity(src_bytes.len());
    let mut props = StringProperties::default();
    if let Some(src_props) = src_props {
        let mut runs = Vec::new();
        let mut covered = 0usize;
        let mut steps = Steps::default();
        for (range, set) in src_props.runs().iter(0..src_bytes.len()) {
            if steps.tick() { cx.native_poll()?; }
            let start = bytes.len();
            emit_promoted_chunked(cx, &mut bytes, &src_bytes[range.clone()], from_byte, to_enc)?;
            covered = range.end;
            if bytes.len() > start { runs.push((bytes.len() - start, set.clone())); }
        }
        if covered < src_bytes.len() {
            emit_promoted_chunked(cx, &mut bytes, &src_bytes[covered..], from_byte, to_enc)?;
        }
        props.append_runs_at(0, romacs_store::Runs::from_runs(runs), src_props.has_uninterned_key());
    } else {
        emit_promoted_chunked(cx, &mut bytes, &src_bytes, from_byte, to_enc)?;
    }
    let mut out = LispString::from_bytes(bytes, true);
    let len = out.bytes().len();
    out.properties = props.into_for_len(len);
    Ok(cx.concat_result(out))
}

fn subst_unibyte_inplace(cx: &mut Leaf<'_>, string: Value, from_byte: u8, to_byte: u8) -> Out {
    let _ = cx.writable_object(string)?;
    let (mut bytes, props) = {
        let v = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?;
        (v.bytes.to_vec(), string_props(cx, string).cloned())
    };
    for (idx, chunk) in bytes.chunks_mut(KERNEL_CHUNK).enumerate() {
        if idx > 0 { cx.native_poll()?; }
        for b in chunk {
            if *b == from_byte { *b = to_byte; }
        }
    }
    let old = cx.object_mut(string)?;
    match old {
        data::Object::Bytes(dst) => *dst = bytes,
        data::Object::String(_) | data::Object::RawString(_) => {
            let mut out = LispString::from_bytes(bytes, false);
            if let Some(p) = props { out.properties = p; }
            *old = data::string_object(out);
        }
        _ => return Err(Fault::Wrong("stringp", string)),
    }
    cx.vm_mut().display_state.string_written(string);
    Ok(string)
}

fn subst_unibyte(cx: &mut Leaf<'_>, string: Value, from_code: u32, to_code: u32, in_place: bool) -> Out {
    let Ok(from_byte) = u8::try_from(from_code) else {
        return if in_place { Ok(string) } else { clone_string_fresh(cx, string) };
    };
    let has_hit = cx.string_ref(string)
        .ok_or_else(|| Fault::Wrong("stringp", string))?
        .bytes.contains(&from_byte);
    if !has_hit {
        return if in_place { Ok(string) } else { clone_string_fresh(cx, string) };
    }
    if in_place { let _ = cx.writable_object(string)?; }
    let Ok(to_byte) = u8::try_from(to_code) else {
        if in_place {
            return Err(Fault::Error("Attempt to store non-byte value into unibyte string".into()));
        }
        return subst_unibyte_promote(cx, string, from_byte, to_code);
    };
    if in_place {
        return subst_unibyte_inplace(cx, string, from_byte, to_byte);
    }
    let mut bytes = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?.bytes.to_vec();
    let props = string_props(cx, string).cloned();
    for (idx, chunk) in bytes.chunks_mut(KERNEL_CHUNK).enumerate() {
        if idx > 0 { cx.native_poll()?; }
        for b in chunk {
            if *b == from_byte { *b = to_byte; }
        }
    }
    let mut out = LispString::from_bytes(bytes, false);
    if let Some(p) = props { out.properties = p; }
    Ok(cx.concat_result(out))
}

fn subst_multibyte_with_props(
    cx: &mut Leaf<'_>,
    string: Value,
    from_enc: &[u8],
    to_enc: &[u8],
    finder: Option<&memchr::memmem::Finder<'_>>,
) -> Result<(Vec<u8>, StringProperties), Fault> {
    let src_bytes = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?.bytes.to_vec();
    let src_props = string_props(cx, string).cloned().unwrap_or_default();
    let mut out_bytes = Vec::with_capacity(src_bytes.len());
    let mut runs = Vec::new();
    let mut covered = 0usize;
    let mut steps = Steps::default();
    for (range, set) in src_props.runs().iter(0..src_bytes.len()) {
        if steps.tick() { cx.native_poll()?; }
        let start = out_bytes.len();
        replace_bytes_in_slice(cx, &mut out_bytes, &src_bytes[range.clone()], from_enc, to_enc, finder)?;
        covered = range.end;
        if out_bytes.len() > start { runs.push((out_bytes.len() - start, set.clone())); }
    }
    if covered < src_bytes.len() {
        replace_bytes_in_slice(cx, &mut out_bytes, &src_bytes[covered..], from_enc, to_enc, finder)?;
    }
    let mut out_props = StringProperties::default();
    out_props.append_runs_at(0, romacs_store::Runs::from_runs(runs), src_props.has_uninterned_key());
    Ok((out_bytes, out_props))
}

fn subst_multibyte_plain(
    cx: &mut Leaf<'_>,
    string: Value,
    from_enc: &[u8],
    to_enc: &[u8],
    finder: Option<&memchr::memmem::Finder<'_>>,
) -> Result<(Vec<u8>, StringProperties), Fault> {
    let src_bytes = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?.bytes.to_vec();
    let mut out_bytes = Vec::with_capacity(src_bytes.len());
    let mut at = 0;
    let mut steps = Steps::default();
    while at < src_bytes.len() {
        if steps.tick() { cx.native_poll()?; }
        let end = at.saturating_add(KERNEL_CHUNK).saturating_add(from_enc.len() - 1).min(src_bytes.len());
        if let Some(rel) = find_pattern_in(&src_bytes[at..end], from_enc, finder) {
            out_bytes.extend_from_slice(&src_bytes[at..at + rel]);
            out_bytes.extend_from_slice(to_enc);
            at += rel + from_enc.len();
        } else if end == src_bytes.len() {
            out_bytes.extend_from_slice(&src_bytes[at..]);
            break;
        } else {
            let step = at.saturating_add(KERNEL_CHUNK);
            out_bytes.extend_from_slice(&src_bytes[at..step]);
            at = step;
        }
    }
    let out_props = string_props(cx, string).filter(|p| !p.is_empty()).cloned().unwrap_or_default();
    Ok((out_bytes, out_props))
}

fn subst_multibyte_build(
    cx: &mut Leaf<'_>,
    string: Value,
    from_enc: &[u8],
    to_enc: &[u8],
) -> Result<LispString, Fault> {
    let finder = (from_enc.len() > 1).then(|| memchr::memmem::Finder::new(from_enc));
    let has_props = string_props(cx, string).is_some_and(|p| !p.is_empty());
    let (out_bytes, out_props) = if has_props && from_enc.len() != to_enc.len() {
        subst_multibyte_with_props(cx, string, from_enc, to_enc, finder.as_ref())?
    } else {
        subst_multibyte_plain(cx, string, from_enc, to_enc, finder.as_ref())?
    };
    let mut out = LispString::from_bytes(out_bytes, true);
    let len = out.bytes().len();
    out.properties = out_props.into_for_len(len);
    Ok(out)
}

fn subst_multibyte(cx: &mut Leaf<'_>, string: Value, from_code: u32, to_code: u32, in_place: bool) -> Out {
    let (mut from_buf, mut to_buf) = ([0u8; 5], [0u8; 5]);
    let from_len = char_string(from_code, &mut from_buf);
    let to_len = char_string(to_code, &mut to_buf);
    let from_enc = &from_buf[..from_len];
    let to_enc = &to_buf[..to_len];
    let has_hit = {
        let bytes = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?.bytes;
        find_pattern_in(bytes, from_enc, None).is_some()
    };
    if !has_hit {
        return if in_place { Ok(string) } else { clone_string_fresh(cx, string) };
    }
    if in_place { let _ = cx.writable_object(string)?; }
    let built = subst_multibyte_build(cx, string, from_enc, to_enc)?;
    if in_place {
        let old = cx.object_mut(string)?;
        *old = data::string_object(built);
        cx.vm_mut().display_state.string_written(string);
        Ok(string)
    } else {
        Ok(cx.concat_result(built))
    }
}

// Replace every occurrence of FROMCHAR with TOCHAR in STRING.
// Native core of `subst-char-in-string' (subr.el): mutates STRING in place
// when INPLACE is non-nil, otherwise returns a fresh copy with exact text
// property character offsets.
defsubr! { name = "romacs--subst-char-in-string", gnu = "romacs:string-ops", effect = MutatesArgs,
fn romacs_subst_char_in_string(cx, fromchar: Value, tochar: Value, string: Value; optional inplace: Value) {
    let from_code = super::str::character(fromchar)?;
    let to_code = super::str::character(tochar)?;
    let multibyte = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?.multibyte;
    let in_place = inplace != Value::NIL;
    cx.quittable(|cx| {
        if multibyte {
            subst_multibyte(cx, string, from_code, to_code, in_place)
        } else {
            subst_unibyte(cx, string, from_code, to_code, in_place)
        }
    })
}}

// --- 3. romacs--split-string ---

fn build_split_byte_pieces(
    cx: &mut Leaf<'_>,
    string: Value,
    pieces: &[(usize, usize)],
    last_end: usize,
    total_bytes: usize,
    keep_empty: bool,
) -> Out {
    let mut items = Vec::with_capacity(pieces.len() + 1);
    let mut steps = Steps::default();
    for &(a, b) in pieces {
        if steps.tick() { cx.native_poll()?; }
        items.push(slice_bytes(cx, string, a..b)?);
    }
    if last_end == 0 {
        if keep_empty || total_bytes > 0 { items.push(string); }
    } else if keep_empty || last_end < total_bytes {
        items.push(slice_bytes(cx, string, last_end..total_bytes)?);
    }
    Ok(cx.list(&items))
}

fn split_default_ws(cx: &mut Leaf<'_>, string: Value, keep_empty: bool) -> Out {
    let bytes = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?.bytes.to_vec();
    let total = bytes.len();
    let mut pieces = Vec::new();
    let mut start = 0usize;
    let mut i = 0usize;
    let mut last_match = None;
    let mut steps = Steps::default();
    while i < total {
        if steps.tick() { cx.native_poll()?; }
        if matches!(bytes[i], b' ' | b'\x0c' | b'\t' | b'\n' | b'\r' | b'\x0b') {
            let sep = i;
            while i < total && matches!(bytes[i], b' ' | b'\x0c' | b'\t' | b'\n' | b'\r' | b'\x0b') {
                i += 1;
            }
            if keep_empty || start < sep { pieces.push((start, sep)); }
            last_match = Some((sep, i));
            start = i;
        } else {
            i += 1;
        }
    }
    if let Some((a, b)) = last_match { publish_single_match(cx, string, a, b); }
    build_split_byte_pieces(cx, string, &pieces, start, total, keep_empty)
}

fn split_literal(cx: &mut Leaf<'_>, string: Value, pat_bytes: &[u8], keep_empty: bool) -> Out {
    let total = cx.string_ref(string).ok_or_else(|| Fault::Wrong("stringp", string))?.bytes.len();
    let matches = find_literal_matches(cx, string, pat_bytes, 0)?;
    let pat_len = pat_bytes.len();
    let mut pieces = Vec::with_capacity(matches.len());
    let mut start = 0usize;
    for &sep in &matches {
        if keep_empty || start < sep { pieces.push((start, sep)); }
        start = sep + pat_len;
    }
    if let Some(&last) = matches.last() { publish_single_match(cx, string, last, last + pat_len); }
    build_split_byte_pieces(cx, string, &pieces, start, total, keep_empty)
}

fn split_regexp_loop(cx: &mut Leaf<'_>, string: Value, sep_re: Value, keep_empty: bool) -> Out {
    let (len, _) = cx.string_shape(string)?;
    let mut ranges = Vec::new();
    let (mut next, mut start) = (0usize, 0usize);
    let mut steps = Steps::default();
    loop {
        if steps.tick() { cx.native_poll()?; }
        let Some((sep, sep_end)) = run_string_match(cx, sep_re, string, next)? else { break };
        if keep_empty || start < sep { ranges.push((start, sep)); }
        next = (next + 1).max(sep_end);
        start = sep_end;
        if start >= len { break; }
    }
    let mut items = Vec::with_capacity(ranges.len() + 1);
    let mut slice_steps = Steps::default();
    for (a, b) in ranges {
        if slice_steps.tick() { cx.native_poll()?; }
        items.push(cx.substring(string, Value::expect_fixnum(a), Value::expect_fixnum(b))?);
    }
    if start == 0 {
        if keep_empty || len > 0 { items.push(string); }
    } else if keep_empty || start < len {
        items.push(cx.substring(string, Value::expect_fixnum(start), Value::expect_fixnum(len))?);
    }
    Ok(cx.list(&items))
}

fn split_regexp(cx: &mut Leaf<'_>, string: Value, sep_re: Value, keep_empty: bool) -> Out {
    let inhibit_slot = cx.vm_mut().slot("inhibit-changing-match-data");
    let saved_inhibit = cx.vm_mut().var(inhibit_slot);
    if saved_inhibit == Value::NIL {
        return split_regexp_loop(cx, string, sep_re, keep_empty);
    }
    let match_buf_slot = cx.vm_mut().slot("#:vm2-match-buffer");
    let saved_buf = cx.vm_mut().var(match_buf_slot);
    let saved_id = cx.match_data_save(saved_buf)?;
    cx.vm_mut().set_var(inhibit_slot, Value::NIL);
    let result = split_regexp_loop(cx, string, sep_re, keep_empty);
    cx.vm_mut().set_var(inhibit_slot, saved_inhibit);
    let restore = cx.match_data_restore(saved_id, saved_buf);
    match result {
        Ok(val) => { restore?; Ok(val) }
        Err(err) => { let _ = restore; Err(err) }
    }
}

// Split STRING on matches of SEPARATORS without trimming.
// Native core of `split-string' (subr.el) when TRIM is nil: reads
// `split-string-default-separators' when SEPARATORS is nil and updates
// match data to match the final `string-match'.
defsubr! { name = "romacs--split-string", gnu = "romacs:string-ops", effect = Global,
fn romacs_split_string(cx, string: Value; optional separators: Value, omit_nulls: Value) {
    let _ = cx.string_shape(string)?;
    let keep_empty = separators != Value::NIL && omit_nulls == Value::NIL;
    let sep_re = if separators == Value::NIL {
        let sym = cx.intern("split-string-default-separators");
        cx.effective_cell(sym)?
    } else {
        separators
    };
    let sep_bytes = cx.string_ref(sep_re).ok_or_else(|| Fault::Wrong("stringp", sep_re))?.bytes.to_vec();
    cx.quittable(|cx| {
        if sep_bytes == DEFAULT_SPLIT_SEPARATORS {
            split_default_ws(cx, string, keep_empty)
        } else if is_plain_ascii_literal(cx, sep_re)? {
            split_literal(cx, string, &sep_bytes, keep_empty)
        } else {
            split_regexp(cx, string, sep_re, keep_empty)
        }
    })
}}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Vm;
    use std::sync::Arc;

    fn eval(source: &str) -> String {
        let mut vm = Vm::new();
        vm.set_collection_floor(1);
        let value = vm.eval_source_raw(&format!("(prin1-to-string {source})")).expect("eval");
        let Ok(text) = crate::prim::Leaf::new(&mut vm).string_text(value) else { panic!("printed string") };
        text
    }

    #[test]
    fn string_replace_basics_identity_multibyte_and_errors() {
        assert_eq!(
            eval(r#"(list
              (romacs--string-replace "foo" "bar" "foo-foo-baz")
              (let ((s "unchanged")) (eq s (romacs--string-replace "xyz" "123" s)))
              (condition-case e (romacs--string-replace "" "x" "abc") (error e))
              (let ((u (unibyte-string ?a 200 ?b)))
                (eq u (romacs--string-replace "λ" "x" u)))
              (let ((m (romacs--string-replace (unibyte-string 200) "X" (string ?a (+ #x3fff00 200) ?b))))
                (list m (multibyte-string-p m)))
              (let ((r (romacs--string-replace "a" "λ" (unibyte-string ?a 200))))
                (list (multibyte-string-p r) (length r) (aref r 0) (aref r 1))))"#),
            r#"("bar-bar-baz" t (wrong-length-argument 0) t ("aXb" t) (t 2 955 4194248))"#
        );
    }

    #[test]
    fn string_replace_preserves_properties_and_match_data() {
        assert_eq!(
            eval(r#"(let ((in (copy-sequence "abXcd"))
                          (to (copy-sequence "YY")))
                      (put-text-property 0 5 'face 'bold in)
                      (put-text-property 0 2 'face 'italic to)
                      (string-match "b" "abc")
                      (let ((out (romacs--string-replace "X" to in)))
                        (list (substring-no-properties out)
                              (get-text-property 0 'face out)
                              (get-text-property 2 'face out)
                              (get-text-property 4 'face out)
                              (match-data t))))"#),
            r#"("abYYcd" bold italic bold (1 2))"#
        );
    }

    #[test]
    fn subst_char_inplace_copy_properties_and_frozen() {
        assert_eq!(
            eval(r#"(let* ((s (copy-sequence "aλb"))
                           (_ (put-text-property 0 1 'p 'first s))
                           (_ (put-text-property 1 2 'p 'mid s))
                           (_ (put-text-property 2 3 'p 'last s))
                           (cp (romacs--subst-char-in-string ?a ?雪 s nil))
                           (unch (romacs--subst-char-in-string ?z ?q s nil))
                           (ip (romacs--subst-char-in-string ?b ?雪 s t))
                           (u (unibyte-string ?a 200))
                           (up (romacs--subst-char-in-string ?a ?λ u nil))
                           (fr (freeze (copy-sequence "abc"))))
                      (list (eq cp s)
                            (eq unch s)
                            (substring-no-properties cp)
                            (get-text-property 0 'p cp)
                            (get-text-property 1 'p cp)
                            (get-text-property 2 'p cp)
                            (eq ip s)
                            (substring-no-properties ip)
                            (get-text-property 2 'p ip)
                            (multibyte-string-p up) (aref up 0) (aref up 1)
                            (condition-case e (romacs--subst-char-in-string ?a ?b fr t) (error (car e)))
                            (condition-case e (romacs--subst-char-in-string ?a ?λ (unibyte-string ?a) t) (error (car e)))))"#),
            r#"(nil nil "雪λb" first mid last t "aλ雪" last t 955 4194248 error error)"#
        );
    }

    #[test]
    fn split_string_semantics_and_match_data() {
        assert_eq!(
            eval(r#"(progn
                      (defvar split-string-default-separators "[ \f\t\n\r\v]+")
                      (list
                       (romacs--split-string "  a  b\tc  " nil nil)
                       (match-data t)
                       (romacs--split-string "abc" "" nil)
                       (romacs--split-string "" "x" nil)
                       (romacs--split-string "" "x" t)
                       (let ((s "plain")) (eq s (car (romacs--split-string s "," nil))))
                       (romacs--split-string "a,b,,c" "," nil)
                       (romacs--split-string "a,b,,c" "," t)
                       (progn (string-match "z" "xz")
                              (let ((inhibit-changing-match-data t))
                                (list (romacs--split-string "a,b" "," nil) (match-data t))))))"#),
            r#"(("a" "b" "c") (8 10) ("" "a" "b" "c" "") ("") nil t ("a" "b" "" "c") ("a" "b" "c") (("a" "b") (1 2)))"#
        );
    }

    #[test]
    fn quit_reachable_in_large_string_ops() {
        let mut vm = Vm::new();
        let signal = Arc::new(crate::quit::QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit_sym = vm.intern("quit");
        let p_big = vm.eval_source_raw("(propertize (make-string 200000 ?a) 'face 'bold)").expect("prop");
        let (a_big, u_big, z, y, comma) = {
            let mut cx = crate::prim::Leaf::new(&mut vm);
            let a = cx.string(&"a".repeat(200_000));
            let u = cx.make_string(vec![b'a'; 200_000], false);
            (a, u, cx.string("z"), cx.string("y"), cx.string(","))
        };
        let is_quit = |res: Out| matches!(res, Err(Fault::Signal(c, _)) if c == quit_sym);
        assert!(signal.interrupt());
        assert!(is_quit(romacs_string_replace(&mut crate::prim::Leaf::new(&mut vm), z, y, a_big)), "string-replace");
        assert!(signal.interrupt());
        assert!(is_quit(romacs_subst_char_in_string(&mut crate::prim::Leaf::new(&mut vm), Value::expect_fixnum(b'a' as usize), Value::expect_fixnum(b'b' as usize), u_big, Value::TRUE)), "subst-unibyte-inplace");
        assert!(signal.interrupt());
        assert!(is_quit(romacs_subst_char_in_string(&mut crate::prim::Leaf::new(&mut vm), Value::expect_fixnum(b'a' as usize), Value::expect_fixnum('λ' as usize), u_big, Value::NIL)), "subst-unibyte-promote");
        assert!(signal.interrupt());
        assert!(is_quit(romacs_subst_char_in_string(&mut crate::prim::Leaf::new(&mut vm), Value::expect_fixnum(b'a' as usize), Value::expect_fixnum('λ' as usize), p_big, Value::NIL)), "subst-multibyte-props");
        assert!(signal.interrupt());
        assert!(is_quit(romacs_split_string(&mut crate::prim::Leaf::new(&mut vm), a_big, comma, Value::NIL)), "split-string");
    }
}
