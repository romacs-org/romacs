//! GNU casefiddle.c:capitalize. Default case mappings are oracle-exported;
//! word membership comes from the current buffer's syntax table.
use super::{Fault, Leaf, Out, Value};
use crate::case_tables::{CASES, WORD_RANGES};
use crate::lstring::{BYTE8_OFFSET, char_string};
use crate::prim::leaf::CaseMapping;

const CASE_CHUNK: usize = crate::quit::POLL_STEPS as usize * 16;
const SIGMA: u32 = 0x3a3;
const FINAL_SIGMA: u32 = 0x3c2;

const ASCII_WORD_DEFAULTS: [u8; 128] = {
    let mut table = [0u8; 128];
    let mut i = 0;
    while i < WORD_RANGES.len() {
        let (from, to, kind) = WORD_RANGES[i];
        if from >= 128 { break; }
        let end = if to < 127 { to } else { 127 };
        let mut c = from;
        while c <= end {
            table[c as usize] = kind;
            c += 1;
        }
        i += 1;
    }
    table
};

/// Default syntax word class (`0` punctuation, `1` word, `2` symbol) for CODE.
#[inline]
pub(crate) fn word_default(code: u32) -> u8 {
    if let Ok(byte @ ..=127) = u8::try_from(code) {
        return ASCII_WORD_DEFAULTS[usize::from(byte)];
    }
    let i = WORD_RANGES.partition_point(|row| row.1 < code);
    WORD_RANGES[i].2
}

fn mapping(code: u32) -> Option<&'static (u32, u32, &'static [u32], &'static [u32])> {
    CASES.binary_search_by_key(&code, |row| row.0).ok().map(|i| &CASES[i])
}

#[derive(Clone, Copy)]
enum CapOut {
    One(u32),
    Many(&'static [u32]),
}

#[derive(Clone, Copy)]
struct CapEntry {
    word: bool,
    start: Option<CapOut>,
    inside: Option<CapOut>,
}

#[inline]
fn push_char_vec(bytes: &mut Vec<u8>, code: u32) {
    if let Ok(byte @ ..=127) = u8::try_from(code) {
        bytes.push(byte);
    } else {
        let mut encoded = [0u8; 5];
        let n = char_string(code, &mut encoded);
        bytes.extend_from_slice(&encoded[..n]);
    }
}

#[inline]
fn push_cap_out(bytes: &mut Vec<u8>, out: CapOut) {
    match out {
        CapOut::One(c) => push_char_vec(bytes, c),
        CapOut::Many(slice) => {
            for &c in slice { push_char_vec(bytes, c); }
        }
    }
}

fn cap_start(code: u32, up: impl FnOnce(u32) -> std::result::Result<u32, Fault>) -> std::result::Result<CapOut, Fault> {
    if let Some(row) = mapping(code).filter(|r| r.2.len() > 1) {
        return Ok(CapOut::Many(row.2));
    }
    Ok(CapOut::One(word_start(code, up)?))
}

fn cap_inside(code: u32, down: Option<impl FnOnce(u32) -> std::result::Result<u32, Fault>>) -> std::result::Result<CapOut, Fault> {
    let Some(down) = down else { return Ok(CapOut::One(code)); };
    if let Some(row) = mapping(code).filter(|r| r.3.len() > 1) {
        return Ok(CapOut::Many(row.3));
    }
    Ok(CapOut::One(down(code)?))
}

struct AsciiCapLuts {
    word: [bool; 128],
    start: [u32; 128],
    inside: [u32; 128],
    all_ascii: bool,
}

fn try_ascii_luts(
    word: [bool; 128],
    up: impl Fn(u32) -> std::result::Result<u32, Fault>,
    down: Option<&impl Fn(u32) -> std::result::Result<u32, Fault>>,
) -> Option<AsciiCapLuts> {
    let (mut start, mut inside, mut all_ascii) = ([0u32; 128], [0u32; 128], true);
    for i in 0..128usize {
        let code = u32::try_from(i).unwrap_or(0);
        let s = word_start(code, &up).ok()?;
        let d = match down { Some(d) => d(code).ok()?, None => code };
        start[i] = s;
        inside[i] = d;
        all_ascii &= s < 128 && d < 128;
    }
    Some(AsciiCapLuts { word, start, inside, all_ascii })
}

struct UnibyteCapLuts {
    word: [bool; 256],
    start: [u8; 256],
    inside: [u8; 256],
}

fn try_unibyte_luts(
    is_word: impl Fn(u32) -> bool,
    up: impl Fn(u32) -> std::result::Result<u32, Fault>,
    down: Option<&impl Fn(u32) -> std::result::Result<u32, Fault>>,
) -> Option<UnibyteCapLuts> {
    let (mut word, mut start, mut inside) = ([false; 256], [0u8; 256], [0u8; 256]);
    for i in 0..256usize {
        let orig = u32::try_from(i).unwrap_or(0);
        let code = if i >= 128 { orig + BYTE8_OFFSET } else { orig };
        word[i] = is_word(code);
        let s = word_start(code, &up).ok()?;
        start[i] = Leaf::byte_case_result(s, orig, false);
        let d = match down { Some(d) => d(code).ok()?, None => code };
        inside[i] = Leaf::byte_case_result(d, orig, false);
    }
    Some(UnibyteCapLuts { word, start, inside })
}

pub(crate) fn capitalized(cx: &mut Leaf<'_>, object: Value, initials: bool) -> Out {
    if let Some(n) = object.integer_value().filter(|n| *n >= 0) {
        // casefiddle.c narrows XFIXNAT to int before checking the range.
        let ch = crate::repr::low_word(n.cast_unsigned());
        if ch > 0x0fff_ffff { return Ok(object); }
        let flags = ch & 0x0fc0_0000;
        let code = ch & !0x0fc0_0000;
        let multibyte = cx.buffer_multibyte()? || code >= 256;
        let code = if !multibyte && (128..256).contains(&code) {
            code + BYTE8_OFFSET
        } else { code };
        let cased = word_start(code, |code| cx.upcase_character(code))?;
        if cased == code { return Ok(object); }
        let cased = if !multibyte && cased >= BYTE8_OFFSET { cased - BYTE8_OFFSET } else { cased };
        return super::checked_fixnum(cased | flags);
    }
    let view = cx.string_ref(object).ok_or_else(|| Fault::Wrong("char-or-string-p", object))?;
    if view.chars == 0 { return Ok(object); }
    let (multibyte, chars, byte_len) = (view.is_multibyte(), view.chars, view.bytes.len());
    let bytes = if !multibyte {
        capitalize_unibyte(cx, object, byte_len, initials)?
    } else if chars == byte_len {
        capitalize_ascii(cx, object, byte_len, initials)?
    } else {
        capitalize_multibyte(cx, object, chars, byte_len, initials)?
    };
    // GNU's multibyte path allocates a property-free string; its unibyte
    // path uses copy-sequence and retains properties.
    Ok(if multibyte { cx.make_string(bytes, true) }
       else { cx.buffer_name_string(object, bytes, false) })
}

fn capitalize_unibyte(cx: &mut Leaf<'_>, object: Value, len: usize, initials: bool) -> std::result::Result<Vec<u8>, Fault> {
    let syntax = cx.word_syntax()?;
    let up = cx.case_table(false)?;
    let down = if initials { None } else { Some(cx.case_table(true)?) };
    let luts = if len >= 256 {
        let (words, up_r, down_r) = cx.cap_readers(syntax, up, down);
        let down_fn = down_r.as_ref().map(|d| move |c| d.character(c, true));
        try_unibyte_luts(|c| words.is_word(c), |c| up_r.character(c, true), down_fn.as_ref())
    } else {
        None
    };
    let mut bytes = Vec::with_capacity(len);
    let mut inword = false;
    for start in (0..len).step_by(CASE_CHUNK) {
        if start > 0 { cx.native_poll()?; }
        let end = len.min(start + CASE_CHUNK);
        if let Some(luts) = &luts {
            let src = &cx.string_ref(object).ok_or_else(|| Fault::Wrong("char-or-string-p", object))?.bytes[start..end];
            for &b in src {
                let idx = usize::from(b);
                bytes.push(if inword { luts.inside[idx] } else { luts.start[idx] });
                inword = luts.word[idx];
            }
        } else {
            let (words, up_r, down_r) = cx.cap_readers(syntax, up, down);
            let src = &cx.string_ref(object).ok_or_else(|| Fault::Wrong("char-or-string-p", object))?.bytes[start..end];
            for &b in src {
                let orig = u32::from(b);
                let code = if b >= 128 { orig + BYTE8_OFFSET } else { orig };
                let out = if inword {
                    match &down_r { Some(d) => d.character(code, true)?, None => code }
                } else {
                    word_start(code, |c| up_r.character(c, true))?
                };
                bytes.push(Leaf::byte_case_result(out, orig, false));
                inword = words.is_word(code);
            }
        }
    }
    Ok(bytes)
}

fn capitalize_ascii(cx: &mut Leaf<'_>, object: Value, len: usize, initials: bool) -> std::result::Result<Vec<u8>, Fault> {
    let syntax = cx.word_syntax()?;
    let up = cx.case_table(false)?;
    let down = if initials { None } else { Some(cx.case_table(true)?) };
    let luts = if len >= 128 {
        let (words, up_r, down_r) = cx.cap_readers(syntax, up, down);
        let down_fn = down_r.as_ref().map(|d| move |c| d.character(c, true));
        try_ascii_luts(words.ascii_table(), |c| up_r.character(c, true), down_fn.as_ref())
    } else {
        None
    };
    let fast = luts.as_ref().filter(|l| l.all_ascii).map(|l| (
        l.start.map(|c| u8::try_from(c).unwrap_or(0)),
        l.inside.map(|c| u8::try_from(c).unwrap_or(0)),
    ));
    let mut bytes = Vec::with_capacity(len);
    let mut inword = false;
    for start in (0..len).step_by(CASE_CHUNK) {
        if start > 0 { cx.native_poll()?; }
        let end = len.min(start + CASE_CHUNK);
        if let (Some(luts), Some((start_u8, inside_u8))) = (&luts, &fast) {
            let src = &cx.string_ref(object).ok_or_else(|| Fault::Wrong("char-or-string-p", object))?.bytes[start..end];
            for &b in src {
                let idx = usize::from(b);
                bytes.push(if inword { inside_u8[idx] } else { start_u8[idx] });
                inword = luts.word[idx];
            }
        } else if let Some(luts) = &luts {
            let src = &cx.string_ref(object).ok_or_else(|| Fault::Wrong("char-or-string-p", object))?.bytes[start..end];
            for &b in src {
                let idx = usize::from(b);
                push_char_vec(&mut bytes, if inword { luts.inside[idx] } else { luts.start[idx] });
                inword = luts.word[idx];
            }
        } else {
            let (words, up_r, down_r) = cx.cap_readers(syntax, up, down);
            let src = &cx.string_ref(object).ok_or_else(|| Fault::Wrong("char-or-string-p", object))?.bytes[start..end];
            for &b in src {
                let code = u32::from(b);
                let out = if inword {
                    match &down_r { Some(d) => d.character(code, true)?, None => code }
                } else {
                    word_start(code, |c| up_r.character(c, true))?
                };
                push_char_vec(&mut bytes, out);
                inword = words.is_word(code);
            }
        }
    }
    Ok(bytes)
}

fn capitalize_multibyte(cx: &mut Leaf<'_>, object: Value, chars: usize, byte_len: usize, initials: bool) -> std::result::Result<Vec<u8>, Fault> {
    let syntax = cx.word_syntax()?;
    let up = cx.case_table(false)?;
    let down = if initials { None } else { Some(cx.case_table(true)?) };
    let luts = if chars >= 128 {
        let (words, up_r, down_r) = cx.cap_readers(syntax, up, down);
        let down_fn = down_r.as_ref().map(|d| move |c| d.character(c, true));
        try_ascii_luts(words.ascii_table(), |c| up_r.character(c, true), down_fn.as_ref())
    } else {
        None
    };
    let mut cache: crate::HashMap<u32, CapEntry> = crate::HashMap::default();
    let mut bytes = Vec::with_capacity(byte_len);
    let (mut pos, mut inword) = (0usize, false);
    while pos < byte_len {
        if pos > 0 { cx.native_poll()?; }
        let (words, up_r, down_r) = cx.cap_readers(syntax, up, down);
        let src = cx.string_ref(object).ok_or_else(|| Fault::Wrong("char-or-string-p", object))?.bytes;
        let mut taken = 0;
        while pos < byte_len && taken < CASE_CHUNK {
            let lead = src[pos];
            if lead < 0x80 {
                let (out, next_word) = ascii_step(lead, inword, luts.as_ref(), |c| words.is_word(c), |c| up_r.character(c, true), down_r.as_ref().map(|d| move |c| d.character(c, true)))?;
                push_char_vec(&mut bytes, out);
                inword = next_word;
                pos += 1;
            } else {
                let (code, width) = crate::lstring::string_char(&src[pos..]);
                let (is_word, out) = resolve_cap_out(&mut cache, chars > 64, code, inword, |c| words.is_word(c), |c| up_r.character(c, true), down_r.as_ref().map(|d| move |c| d.character(c, true)))?;
                let next_pos = pos + width;
                emit_multibyte_cap(&mut bytes, code, out, inword, down_r.is_some(), |c| words.is_word(c), src, next_pos);
                inword = is_word;
                pos = next_pos;
            }
            taken += 1;
        }
    }
    Ok(bytes)
}

#[inline]
fn ascii_step(
    lead: u8,
    inword: bool,
    luts: Option<&AsciiCapLuts>,
    is_word: impl FnOnce(u32) -> bool,
    up: impl FnOnce(u32) -> std::result::Result<u32, Fault>,
    down: Option<impl FnOnce(u32) -> std::result::Result<u32, Fault>>,
) -> std::result::Result<(u32, bool), Fault> {
    if let Some(l) = luts {
        let idx = usize::from(lead);
        return Ok((if inword { l.inside[idx] } else { l.start[idx] }, l.word[idx]));
    }
    let code = u32::from(lead);
    let out = if inword {
        match down { Some(d) => d(code)?, None => code }
    } else {
        word_start(code, up)?
    };
    Ok((out, is_word(code)))
}

#[inline]
fn resolve_cap_out(
    cache: &mut crate::HashMap<u32, CapEntry>,
    use_cache: bool,
    code: u32,
    inword: bool,
    is_word: impl FnOnce(u32) -> bool,
    up: impl FnOnce(u32) -> std::result::Result<u32, Fault>,
    down: Option<impl FnOnce(u32) -> std::result::Result<u32, Fault>>,
) -> std::result::Result<(bool, CapOut), Fault> {
    if !use_cache {
        let out = if inword { cap_inside(code, down)? } else { cap_start(code, up)? };
        return Ok((is_word(code), out));
    }
    if let Some(entry) = cache.get_mut(&code) {
        let slot = if inword { &mut entry.inside } else { &mut entry.start };
        let out = if let Some(hit) = *slot {
            hit
        } else {
            let computed = if inword { cap_inside(code, down)? } else { cap_start(code, up)? };
            *slot = Some(computed);
            computed
        };
        return Ok((entry.word, out));
    }
    let out = if inword { cap_inside(code, down)? } else { cap_start(code, up)? };
    let word = is_word(code);
    let entry = if inword { CapEntry { word, start: None, inside: Some(out) } } else { CapEntry { word, start: Some(out), inside: None } };
    cache.insert(code, entry);
    Ok((word, out))
}

#[expect(clippy::too_many_arguments, reason = "internal per-character emitter avoids intermediate allocation")]
fn emit_multibyte_cap(
    bytes: &mut Vec<u8>,
    code: u32,
    out: CapOut,
    inword: bool,
    downcase_inword: bool,
    is_word: impl FnOnce(u32) -> bool,
    src: &[u8],
    next_pos: usize,
) {
    if inword && downcase_inword && code == SIGMA && !matches!(out, CapOut::One(SIGMA)) {
        let next_is_word = next_pos < src.len() && {
            let (next_code, _) = if src[next_pos] < 0x80 {
                (u32::from(src[next_pos]), 1)
            } else {
                crate::lstring::string_char(&src[next_pos..])
            };
            is_word(next_code)
        };
        if !next_is_word {
            push_char_vec(bytes, FINAL_SIGMA);
            return;
        }
    }
    push_cap_out(bytes, out);
}

/// `case_character` over CHARS for `capitalize`, or `upcase-initials` when
/// INITIALS: what each character becomes, a byte from 128 up given as its
/// raw-byte character. In a buffer, a character with
/// the syntax prefix flag (PREFIXES) starts no word.
pub(crate) fn capitalized_chars(cx: &mut Leaf<'_>, chars: &[u32], prefixes: Option<&[bool]>, initials: bool) -> std::result::Result<Vec<CaseMapping>, Fault> {
    let words = word_flags(cx, chars)?;
    let (mut inword, mut i) = (false, 0);
    // Polled between chunks, each with its own readers.
    cx.per_code_polled(chars, |cx, part| {
        let (up, down) = cx.capitalization_readers(initials)?;
        let mut cased = Vec::with_capacity(part.len());
        for &code in part {
            let special = |full: &'static [u32]| (full.len() > 1).then(|| CaseMapping::Expansion(full.to_vec()));
            let row = (code >= 128).then(|| mapping(code)).flatten();
            let out = if inword {
                if let Some(down) = &down {
                    let mapped = row.and_then(|r| special(r.3)).map_or_else(
                        || down.character(code, true).map(CaseMapping::One), Ok)?;
                    if code == SIGMA && mapped.as_slice() != [code] && !words.get(i + 1).copied().unwrap_or(false) {
                        CaseMapping::One(FINAL_SIGMA)
                    } else {
                        mapped
                    }
                } else {
                    CaseMapping::One(code)
                }
            } else {
                row.and_then(|r| special(r.2)).map_or_else(
                    || word_start(code, |code| up.character(code, true)).map(CaseMapping::One), Ok)?
            };
            cased.push(out);
            inword = words[i] && (inword || !prefixes.is_some_and(|p| p[i]));
            i += 1;
        }
        Ok(cased)
    })
}

/// Whether each of CHARS is a word character to casefiddle.c: the
/// current syntax table, else GNU's standard syntax.
pub(crate) fn word_flags(cx: &mut Leaf<'_>, chars: &[u32]) -> std::result::Result<Vec<bool>, Fault> {
    let syntax = cx.word_syntax()?;
    cx.per_code_polled(chars, |cx, part| {
        let reader = cx.word_reader(syntax);
        Ok(part.iter().map(|&code| reader.is_word(code)).collect())
    })
}

defsubr! { name = "capitalize", gnu = "casefiddle.c:400", effect = Reads,
fn capitalize(cx, object: Value) {
    cx.quittable(|cx| capitalized(cx, object, false))
}}

defsubr! { name = "upcase-initials", gnu = "casefiddle.c:418", effect = Reads,
fn upcase_initials(cx, object: Value) {
    cx.quittable(|cx| capitalized(cx, object, true))
}}

/// `case_character`'s one-character titlecase of CODE at a word start: its
/// titlecase property when that changes it, a titlecase letter itself
/// (its uppercase differs), else the current upcase table.
fn word_start(code: u32, upper: impl FnOnce(u32) -> std::result::Result<u32, Fault>) -> std::result::Result<u32, Fault> {
    if code < 128 {
        return if (97..=122).contains(&code) { Ok(code - 32) } else { upper(code) };
    }
    match mapping(code) {
        Some(row) if row.1 != code => Ok(row.1),
        _ if Leaf::unicode_upcase(code) != code => Ok(code),
        _ => upper(code),
    }
}

#[cfg(test)]
mod tests {
    use super::{CASE_CHUNK, Fault, Leaf, capitalized};
    use crate::quit::QuitSignal;
    use std::sync::Arc;

    #[test]
    fn streaming_capitalize_handles_sigma_across_chunk_boundaries_and_overrides() {
        let mut vm = crate::Vm::new();
        let pad_m2 = "a ".repeat((CASE_CHUNK - 2) / 2);
        let pad_m1 = format!("{pad_m2} ");
        for (input, initials, expected_tail, label) in [
            (format!("{pad_m2}ΟΣ "), false, "Ος ", "capitalize sigma at chunk-1 before space"),
            (format!("{pad_m2}ΟΣΑ"), false, "Οσα", "capitalize sigma at chunk-1 before word"),
            (format!("{pad_m1}ΟΣ"), false, "Ος", "capitalize sigma at chunk+1 at eof"),
            (format!("{pad_m2}ΟΣ "), true, "ΟΣ ", "upcase-initials preserves in-word sigma"),
        ] {
            let s = vm.make_lisp_string(input.into_bytes(), true);
            let out = Leaf::new(&mut vm).quittable(|cx| capitalized(cx, s, initials)).ok().unwrap();
            let got = std::str::from_utf8(vm.str_view(out).unwrap().bytes).unwrap();
            assert!(got.ends_with(expected_tail), "{label}: got tail {:?}", &got[got.len().saturating_sub(12)..]);
        }

        // Custom syntax table (native startup case table) + custom case table overrides on long ASCII & unibyte strings.
        let syn_out = vm.eval_source_raw(
            r#"(with-temp-buffer
                 (set-syntax-table (copy-syntax-table))
                 (modify-syntax-entry ?- "w")
                 (list (capitalize "ΟΣ-") (capitalize "ΟΣ ")))"#,
        ).unwrap();
        assert_eq!(vm.display(syn_out).unwrap(), r#"("Οσ-" "Ος ")"#);

        let out = vm.eval_source_raw(
            &format!(
                r#"(let* ((d (copy-sequence (standard-case-table)))
                          (u (copy-sequence (char-table-extra-slot d 0))))
                     (aset d ?B ?x)
                     (aset d ?Σ ?σ)
                     (aset u ?1 #x0100)
                     (set-char-table-extra-slot d 0 u)
                     (with-temp-buffer
                       (set-case-table d)
                       (set-syntax-table (copy-syntax-table))
                       (modify-syntax-entry ?- "w")
                       (let* ((long-ascii (string-to-multibyte (concat (make-string {CASE_CHUNK} ?a) "-B 1B")))
                              (res (capitalize long-ascii))
                              (uni (propertize (string-as-unibyte (concat (make-string 300 ?a) " B")) 'face 'bold))
                              (mb (propertize (string-to-multibyte (concat (make-string 300 ?a) " B")) 'face 'bold))
                              (u-res (capitalize (unibyte-string 97 66)))
                              (u-long (capitalize uni))
                              (m-long (capitalize mb)))
                         (list
                           (substring res {CASE_CHUNK})
                           (append u-res nil)
                           (get-text-property 0 'face u-long)
                           (get-text-property 0 'face m-long)
                           (multibyte-string-p u-long)
                           (multibyte-string-p m-long)
                           (capitalize "ΟΣ-")
                           (capitalize "ΟΣ ")))))"#,
            ),
        ).unwrap();
        assert_eq!(vm.display(out).unwrap(), r#"("-x Āx" (65 120) bold nil nil t "Οσ-" "Ος ")"#);

        // QuitSignal interrupts long ASCII and multibyte capitalize/upcase-initials.
        let signal = Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.intern("quit");
        let long_ascii = vm.make_lisp_string(vec![b'a'; CASE_CHUNK * 2 + 10], true);
        let long_multi = vm.make_lisp_string("αΣ ".repeat(CASE_CHUNK).into_bytes(), true);
        for (val, initials, label) in [
            (long_ascii, false, "capitalize ascii"),
            (long_ascii, true, "upcase-initials ascii"),
            (long_multi, false, "capitalize multi"),
            (long_multi, true, "upcase-initials multi"),
        ] {
            assert!(signal.interrupt());
            let res = Leaf::new(&mut vm).quittable(|cx| capitalized(cx, val, initials));
            assert!(matches!(res, Err(Fault::Signal(sym, _)) if sym == quit), "{label} quit");
            vm.mutator.quit_ends();
        }
    }

    #[test]
    fn capitalize_ignores_unreached_malformed_case_entries_and_signals_reached() {
        let mut vm = crate::Vm::new();
        let out = vm.eval_source_raw(
            r#"(let* ((d (copy-sequence (standard-case-table)))
                      (u (copy-sequence (char-table-extra-slot d 0))))
                 (aset d ?z #x400000)
                 (aset u ?Z #x400000)
                 (aset u ?Ω #x400000)
                 (aset d ?Δ #x400000)
                 (set-char-table-extra-slot d 0 u)
                 (with-temp-buffer
                   (set-case-table d)
                   (let ((ascii (string-to-multibyte (make-string 128 ?A)))
                         (uni (string-as-unibyte (make-string 256 ?A)))
                         (long-inword-omega (concat (make-string 128 ?a) "Ω"))
                         (long-start-delta (concat (make-string 128 ? ) "Δ")))
                     (list
                       (length (capitalize ascii))
                       (aref (capitalize ascii) 0)
                       (aref (capitalize ascii) 1)
                       (length (capitalize uni))
                       (aref (capitalize uni) 0)
                       (aref (capitalize uni) 1)
                       ;; Single-direction non-ASCII: short & long (cached) ignore unreached opposite direction.
                       (capitalize "aΩ")
                       (capitalize "Δ")
                       (aref (capitalize long-inword-omega) 128)
                       (aref (capitalize long-start-delta) 128)
                       ;; Reached malformed entries still signal wrong-type-argument characterp 4194304.
                       (condition-case e (capitalize "Ω") (wrong-type-argument (list (car e) (nth 1 e) (nth 2 e))))
                       (condition-case e (capitalize "aΔ") (wrong-type-argument (list (car e) (nth 1 e) (nth 2 e))))
                       (condition-case e (capitalize (concat long-inword-omega " Ω"))
                         (wrong-type-argument (list (car e) (nth 1 e) (nth 2 e))))
                       (condition-case e (capitalize (string-to-multibyte (concat (make-string 128 ?A) "z")))
                         (wrong-type-argument (list (car e) (nth 1 e) (nth 2 e))))
                       (condition-case e (capitalize (string-as-unibyte (concat (make-string 256 ?A) "z")))
                         (wrong-type-argument (list (car e) (nth 1 e) (nth 2 e))))))))"#,
        ).unwrap();
        assert_eq!(
            vm.display(out).unwrap(),
            r#"(128 65 97 256 65 97 "AΩ" "Δ" 937 916 (wrong-type-argument characterp 4194304) (wrong-type-argument characterp 4194304) (wrong-type-argument characterp 4194304) (wrong-type-argument characterp 4194304) (wrong-type-argument characterp 4194304))"#
        );
    }
}
