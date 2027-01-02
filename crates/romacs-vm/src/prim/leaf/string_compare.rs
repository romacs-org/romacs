//! fns.c `Fcompare_strings`' loop over strings and symbol names where they
//! lie: the characters are decoded from the bytes, a pair that differs is
//! folded through the buffer's upcase table read flat, and neither text is
//! copied but an escaped symbol name's decoding (`Leaf::read_symbol_name`).
use super::{Fault, Kind, Leaf, Value};
use crate::lstring::{BYTE8_OFFSET, StrView};
use std::cmp::Ordering;

/// The characters START..END of a string or of a symbol's name, END the
/// text's end when past it.
#[derive(Clone, Copy)]
pub(crate) struct Span {
    pub(crate) text: Value,
    pub(crate) start: usize,
    pub(crate) end: usize,
}

/// COUNT of VIEW's characters after its first SKIPPED.
fn after(view: StrView<'_>, skipped: usize, count: usize) -> impl Iterator<Item = u32> + '_ {
    codes(view, skipped.saturating_add(count)).skip(skipped)
}

/// VIEW's first COUNT characters, a unibyte string's bytes above ASCII as
/// raw bytes.
fn codes(view: StrView<'_>, count: usize) -> impl Iterator<Item = u32> + '_ {
    let (mut rest, multibyte) = (view.bytes, view.multibyte);
    let next = move || {
        let (&lead, tail) = rest.split_first()?;
        let (code, width) = match lead {
            0..0x80 => (u32::from(lead), 1),
            _ if multibyte => crate::lstring::string_char(rest),
            _ => (u32::from(lead) + BYTE8_OFFSET, 1),
        };
        rest = if width == 1 { tail } else { &rest[width..] };
        Some(code)
    };
    std::iter::from_fn(next).take(count)
}

/// How the character sequences A and B order, how many characters match
/// before they part, and whether they part at two characters rather than
/// at the end of one. Characters that differ are compared as FOLD gives
/// each.
fn parting(a: impl Iterator<Item = u32>, b: impl Iterator<Item = u32>, fold: impl Fn(u32) -> std::result::Result<u32, Fault>)
    -> std::result::Result<(Ordering, usize, bool), Fault> {
    let (mut a, mut b, mut matched) = (a, b, 0);
    loop {
        match (a.next(), b.next()) {
            (Some(x), Some(y)) if x == y => {}
            (Some(x), Some(y)) => {
                let (x, y) = (fold(x)?, fold(y)?);
                if x != y { return Ok((x.cmp(&y), matched, true)); }
            }
            (x, y) => return Ok((x.is_some().cmp(&y.is_some()), matched, false)),
        }
        matched += 1;
    }
}

/// The complete characters in the first END bytes of VIEW. A chunk can
/// split a character even when its bytes match in both strings.
fn whole_prefix(view: StrView<'_>, mut end: usize) -> (usize, usize) {
    if end == view.bytes.len() { return (end, view.chars); }
    if !view.multibyte || view.bytes.len() == view.chars { return (end, end); }
    while view.bytes[end] & 0xc0 == 0x80 { end -= 1; }
    (end, view.bytes[..end].iter().filter(|&&byte| byte & 0xc0 != 0x80).count())
}

/// Byte offsets after each matching chunk, possibly inside a character.
fn matching_chunks<'a>(a: &'a [u8], b: &'a [u8]) -> impl Iterator<Item = usize> + 'a {
    let mut off = 0;
    std::iter::from_fn(move || {
        let end = a.len().min(off + crate::quit::KERNEL_CHUNK);
        if end == off || a[off..end] != b[off..end] { return None; }
        off = end;
        Some(end)
    })
}

const PIECE: usize = 64;

/// Equal bytes up to the piece containing the first difference, leaving
/// at most PIECE - 1 matching bytes for the decoder.
fn shared_bytes(a: &[u8], b: &[u8]) -> usize {
    let low = matching_chunks(a, b).last().unwrap_or(0);
    let pieces = a[low..].chunks(PIECE).zip(b[low..].chunks(PIECE))
        .take_while(|(x, y)| x == y).count();
    a.len().min(low + PIECE * pieces)
}

/// How many of the bytes A and B start with are pairs of ASCII characters that
/// ASCII gives one character for: none of them needs decoding.
fn ascii_pairs(a: &[u8], b: &[u8], ascii: impl Fn(u8) -> Option<u8>) -> usize {
    a.iter().zip(b).take_while(|&(&x, &y)| ascii(x).is_some_and(|x| ascii(y) == Some(x))).count()
}

/// Skip shared bytes and ASCII that matches before decoding, only when
/// neither view has characters left to skip; shared bytes, when both use the
/// same representation. ASCII is FOLD of an ASCII character where that is
/// one, or None to leave it to FOLD; the two come as one value, to be handed
/// on as one.
fn view_parting(
    (mut a, sa, na): (StrView<'_>, usize, usize),
    (mut b, sb, nb): (StrView<'_>, usize, usize),
    (ascii, fold): &(impl Fn(u8) -> Option<u8>, impl Fn(u32) -> std::result::Result<u32, Fault>),
) -> std::result::Result<(Ordering, usize, bool), Fault> {
    if sa != 0 || sb != 0 {
        return parting(after(a, sa, na), after(b, sb, nb), fold);
    }
    let mut matched = 0;
    if a.multibyte == b.multibyte {
        // N bytes cover at most N characters. Repeat for dense multibyte text.
        let limit = na.min(nb).min(a.chars).min(b.chars);
        while limit - matched >= PIECE {
            let n = limit - matched;
            let bytes = shared_bytes(&a.bytes[..n], &b.bytes[..n]);
            let (off, chars) = whole_prefix(a, bytes);
            matched += chars;
            a.bytes = &a.bytes[off..];
            b.bytes = &b.bytes[off..];
            a.chars -= chars;
            b.chars -= chars;
            if bytes < n { break; }
        }
    }
    let pairs = ascii_pairs(&a.bytes[..a.bytes.len().min(na - matched)], &b.bytes[..b.bytes.len().min(nb - matched)], ascii);
    (a.bytes, b.bytes) = (&a.bytes[pairs..], &b.bytes[pairs..]);
    matched += pairs;
    let (order, rest, differ) = parting(codes(a, na - matched), codes(b, nb - matched), fold)?;
    Ok((order, matched + rest, differ))
}

/// A prefix query compared with names still in the buffer model.
pub(crate) struct BufferNamePrefix {
    input: Vec<u32>,
    upcase: Option<(super::casing::CaseTable, bool)>,
}

impl BufferNamePrefix {
    pub(crate) fn is_empty(&self) -> bool { self.input.is_empty() }

    pub(crate) fn matches(&self, cx: &Leaf<'_>, name: &crate::buffer::BufferName) -> std::result::Result<bool, Fault> {
        let length = self.input.len();
        if length == 0 { return Ok(true); }
        let characters = name.characters();
        let name_codes = || codes(StrView { bytes: &characters, chars: 0, multibyte: true }, length);
        if characters.len() < length || (!characters[..length].is_ascii() && name_codes().count() < length) {
            return Ok(false);
        }
        let (order, matched, differ) = parting(name_codes(), self.input.iter().copied(), Ok)?;
        let Some((table, multibyte)) = self.upcase.filter(|_| differ) else {
            return Ok(order == Ordering::Equal);
        };
        let upcase = table.reader(cx.vm);
        let (order, _, _) = parting(name_codes().skip(matched), self.input[matched..].iter().copied(),
                                     |code| upcase.character(code, multibyte))?;
        Ok(order == Ordering::Equal)
    }
}

impl Leaf<'_> {
    pub(crate) fn buffer_name_prefix(&mut self, input: Value, fold: bool) -> std::result::Result<BufferNamePrefix, Fault> {
        let view = self.string_view_from(input, 0)?;
        let input = codes(view, view.chars).collect::<Vec<_>>();
        let upcase = if fold && !input.is_empty() {
            Some((self.case_table(false)?, self.buffer_multibyte()?))
        } else {
            None
        };
        Ok(BufferNamePrefix { input, upcase })
    }
    /// F of the text a comparison reads of VALUE, with how many of its
    /// characters to skip to reach character FROM: a string's from FROM, or
    /// a symbol's whole name as Lisp reads it (minibuf.c `Fassoc_string`).
    fn with_compared<R>(&self, value: Value, from: usize, f: impl FnOnce(StrView<'_>, usize) -> R)
        -> std::result::Result<R, Fault> {
        match self.symbol_key(value) {
            Some(key) => Ok(self.read_symbol_name(value, key, |name| f(name, from))),
            None => Ok(f(self.vm.str_view_from(value, from).ok_or_else(|| Fault::Wrong("stringp", value))?, 0)),
        }
    }

    /// Whether a comparison reads VALUE: a string or a symbol.
    pub(crate) fn compared_text_p(&self, value: Value) -> bool {
        matches!(self.kind(value), Kind::Symbol | Kind::String | Kind::Bytes)
    }

    /// A and B's parting from character SKIP of each, as FOLDS fold
    /// (`view_parting`).
    fn text_parting(&self, a: Span, b: Span, skip: usize, folds: &(impl Fn(u8) -> Option<u8>, impl Fn(u32) -> std::result::Result<u32, Fault>))
        -> std::result::Result<(Ordering, usize, bool), Fault> {
        let (from_a, from_b) = (a.start + skip, b.start + skip);
        let (count_a, count_b) = (a.end.saturating_sub(from_a), b.end.saturating_sub(from_b));
        let (order, matched, differ) = self.with_compared(a.text, from_a, |va, sa| {
            self.with_compared(b.text, from_b, |vb, sb| view_parting((va, sa, count_a), (vb, sb, count_b), folds))
        })???;
        Ok((order, skip + matched, differ))
    }

    /// `Fcompare_strings` over A and B: their order, and how many characters
    /// match before the one that decides it. With FOLD, two characters
    /// that differ are compared as `upcase` gives each in the current
    /// buffer; its table is looked for at the first such pair, not before.
    pub(crate) fn compare_text(&mut self, a: Span, b: Span, fold: bool) -> std::result::Result<(Ordering, usize), Fault> {
        let (order, matched, differ) = self.text_parting(a, b, 0, &(|_| None, Ok))?;
        if !(fold && differ) { return Ok((order, matched)); }
        let (table, multibyte) = (self.case_table(false)?, self.buffer_multibyte()?);
        let upcase = table.reader(self.vm);
        let (order, matched, _) = self.text_parting(a, b, matched, &(|byte| upcase.ascii(byte), |code| upcase.character(code, multibyte)))?;
        Ok((order, matched))
    }

    /// `Fassoc_string`: O(1)-space cycle detection via `TailWalk`, quit polling
    /// via `Steps`, delayed `key` validation, lazily hoisted case setup, and
    /// byte-slice comparison when representations agree.
    pub(crate) fn assoc_string(&mut self, key: Value, list: Value, fold: bool) -> std::result::Result<Value, Fault> {
        let mut tail = list;
        let mut walk = crate::tails::TailWalk::new(list);
        let mut steps = crate::quit::Steps::default();
        let mut key_checked = false;
        let mut case = None;
        while let Some((element, rest)) = self.pair(tail) {
            if steps.tick() { self.native_poll()?; }
            let candidate = self.pair(element).map_or(element, |(car, _)| car);
            if self.compared_text_p(candidate) {
                if !key_checked {
                    if !self.compared_text_p(key) { return Err(Fault::Wrong("stringp", key)); }
                    key_checked = true;
                }
                if self.assoc_equal(candidate, key, fold, &mut case)? { return Ok(element); }
            }
            tail = rest;
            if walk.cycle(tail) { return Err(Fault::Circular(list)); }
        }
        Ok(Value::NIL)
    }

    fn assoc_equal(
        &mut self,
        a: Value,
        b: Value,
        fold: bool,
        case: &mut Option<(super::casing::CaseTable, bool)>,
    ) -> std::result::Result<bool, Fault> {
        if a == b { return Ok(true); }
        let mut skip = 0usize;
        loop {
            let outcome = self.with_compared(a, skip, |va, sa| {
                self.with_compared(b, skip, |vb, sb| {
                    compare_assoc_views((va, sa), (vb, sb), skip, fold, *case, self.vm)
                })
            })???;
            match outcome {
                AssocOutcome::Equal => return Ok(true),
                AssocOutcome::Different => return Ok(false),
                AssocOutcome::Poll(at) => {
                    self.native_poll()?;
                    skip = at;
                }
                AssocOutcome::NeedCase(at) => {
                    *case = Some((self.case_table(false)?, self.buffer_multibyte()?));
                    skip = at;
                }
            }
        }
    }
}

enum AssocOutcome {
    Equal,
    Different,
    NeedCase(usize),
    Poll(usize),
}

/// Chunked `memcmp` over two views sharing multibyteness, character count and
/// byte length. Returns `None` if a chunk differs and `fold` must inspect it.
fn bytes_equal_polled(
    va: StrView<'_>,
    vb: StrView<'_>,
    skip: usize,
    fold: bool,
    vm: &crate::Vm,
) -> Option<AssocOutcome> {
    for off in matching_chunks(va.bytes, vb.bytes) {
        if off == va.bytes.len() { return Some(AssocOutcome::Equal); }
        if vm.native_stop_due() {
            return Some(AssocOutcome::Poll(skip + whole_prefix(va, off).1));
        }
    }
    if va.bytes.is_empty() { Some(AssocOutcome::Equal) } else { (!fold).then_some(AssocOutcome::Different) }
}

fn parting_polled(
    mut a: impl Iterator<Item = u32>,
    mut b: impl Iterator<Item = u32>,
    skip: usize,
    fold: bool,
    case: Option<(super::casing::CaseTable, bool)>,
    vm: &crate::Vm,
) -> std::result::Result<AssocOutcome, Fault> {
    const PART: usize = crate::quit::KERNEL_CHUNK;
    let upcase = case.map(|(t, mb)| (t.reader(vm), mb));
    let (mut matched, mut chunk) = (skip, 0usize);
    loop {
        if chunk == PART {
            if vm.native_stop_due() { return Ok(AssocOutcome::Poll(matched)); }
            chunk = 0;
        }
        match (a.next(), b.next()) {
            (Some(x), Some(y)) if x == y => {}
            (Some(x), Some(y)) if fold => {
                let Some((ref reader, mb)) = upcase else {
                    return Ok(AssocOutcome::NeedCase(matched));
                };
                if reader.character(x, mb)? != reader.character(y, mb)? {
                    return Ok(AssocOutcome::Different);
                }
            }
            (None, None) => return Ok(AssocOutcome::Equal),
            _ => return Ok(AssocOutcome::Different),
        }
        matched += 1;
        chunk += 1;
    }
}

fn compare_assoc_views(
    (va, sa): (StrView<'_>, usize),
    (vb, sb): (StrView<'_>, usize),
    skip: usize,
    fold: bool,
    case: Option<(super::casing::CaseTable, bool)>,
    vm: &crate::Vm,
) -> std::result::Result<AssocOutcome, Fault> {
    let (rem_a, rem_b) = (va.chars.saturating_sub(sa), vb.chars.saturating_sub(sb));
    if !fold && rem_a != rem_b {
        return Ok(AssocOutcome::Different);
    }
    if sa == 0 && sb == 0 && va.multibyte == vb.multibyte && va.chars == vb.chars {
        if va.bytes.len() == vb.bytes.len() {
            if let Some(outcome) = bytes_equal_polled(va, vb, skip, fold, vm) {
                return Ok(outcome);
            }
        } else if !fold {
            return Ok(AssocOutcome::Different);
        }
    }
    parting_polled(after(va, sa, usize::MAX), after(vb, sb, usize::MAX), skip, fold, case, vm)
}

#[cfg(test)]
mod assoc_tests {
    use super::{Fault, Leaf};
    use crate::{QuitSignal, Value, Vm};

    #[test]
    fn compare_strings_counts_whole_characters_at_shared_byte_boundaries() {
        let mut vm = Vm::new();
        // The last byte of the first chunk starts either α or β.
        let n = crate::quit::KERNEL_CHUNK;
        let result = vm.eval_source_raw(&format!(r#"
            (let* ((prefix (concat "γ" (make-string {} ?x)))
                   (a (concat prefix "α!"))
                   (b (concat prefix "β!"))
                   (pad (string-to-unibyte (make-string 80 ?x))))
              (list (compare-strings a nil nil b nil nil)
                    (compare-strings (concat pad "é!") nil nil
                                     (concat pad (unibyte-string 195 169 33)) nil nil)
                    (compare-strings a nil 100 b nil 100)
                    (compare-strings b nil nil a nil 100)))"#, n - 3)).unwrap();
        assert_eq!(vm.display(result).unwrap(), format!("(-{} -81 t 101)", n - 1));
    }

    #[test]
    fn assoc_string_covers_cycles_early_match_dotted_lazy_key_raw_bytes_and_custom_fold() {
        let mut vm = Vm::new();
        // Dotted tail, delayed key validation, raw byte vs multibyte raw byte vs Latin-1.
        let res = vm.eval_source_raw(r#"(list
            (assoc-string "z" '(("a" . 1) ("b" . 2) . not-a-list))
            (assoc-string 123 '(1 2 (3 . 4)))
            (condition-case e (assoc-string 123 '(1 "a")) (error (list (car e) (nth 1 e) (nth 2 e))))
            (and (assoc-string (unibyte-string 233) (list (list (string-to-multibyte (unibyte-string 233))))) t)
            (assoc-string (unibyte-string 233) '(("é" . 1))))"#).unwrap();
        assert_eq!(vm.display(res).unwrap(), "(nil nil (wrong-type-argument stringp 123) t nil)");
        // Circular list: early match before cycle succeeds; miss signals (circular-list <original-list>).
        let circ = vm.eval_source_raw(r#"(let* ((loop (list '("b" . 2) '("c" . 3)))
              (head (cons '("a" . 1) loop)))
            (setcdr (cdr loop) loop)
            (list (assoc-string "a" head)
                  (condition-case e (assoc-string "z" head) (circular-list (eq (car (cdr e)) head)))))"#).unwrap();
        assert_eq!(vm.display(circ).unwrap(), "((\"a\" . 1) t)");
        // Custom upcase folding and unequal-length malformed case-table semantics (R4-F1).
        let fold = vm.eval_source_raw(r#"(with-temp-buffer
            (let* ((d (copy-sequence (standard-case-table)))
                   (u (copy-sequence (char-table-extra-slot d 0))))
              (aset u ?a ?Z)
              (set-char-table-extra-slot d 0 u)
              (set-case-table d)
              (list (assoc-string "Z" '(("a" . hit)) t)
                    (assoc-string "A" '(("a" . hit)) t))))"#).unwrap();
        assert_eq!(vm.display(fold).unwrap(), "((\"a\" . hit) nil)");
        let malformed = vm.eval_source_raw(r#"(with-temp-buffer
            (let* ((d (copy-sequence (standard-case-table)))
                   (u (copy-sequence (char-table-extra-slot d 0))))
              (aset u ?a #x400000)
              (set-char-table-extra-slot d 0 u)
              (set-case-table d)
              (list (condition-case e (assoc-string "X" '("ab" "X") t) (error e))
                    (assoc-string "X" '("ba" "X") t)
                    (assoc-string "b" '("ba" "b") t))))"#).unwrap();
        assert_eq!(vm.display(malformed).unwrap(), "((wrong-type-argument characterp 4194304) \"X\" \"b\")");
    }

    #[test]
    fn assoc_string_polls_quit_across_long_lists_and_long_strings() {
        let mut vm = Vm::new();
        let signal = std::sync::Arc::new(QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();
        let quit = vm.eval_source_raw("'quit").unwrap();
        // Quit during long list walk.
        let list = vm.eval_source_raw(r#"(make-list 20000 "x")"#).unwrap();
        let key = vm.eval_source_raw(r#""z""#).unwrap();
        assert!(signal.interrupt());
        let outcome = Leaf::new(&mut vm).quittable(|cx| cx.assoc_string(key, list, false));
        assert!(matches!(outcome, Err(Fault::Signal(cond, _)) if cond == quit));
        // Quit during long folded string comparison (R4-F3).
        let long_key = vm.eval_source_raw("(make-string 100000 ?a)").unwrap();
        let long_list = vm.eval_source_raw("(list (make-string 100000 ?A))").unwrap();
        assert!(signal.interrupt());
        let outcome = Leaf::new(&mut vm).quittable(|cx| cx.assoc_string(long_key, long_list, true));
        assert!(matches!(outcome, Err(Fault::Signal(cond, _)) if cond == quit));
        // Quit during long exact byte comparison (fold = false).
        let exact_list = vm.eval_source_raw("(list (make-string 100000 ?a))").unwrap();
        assert!(signal.interrupt());
        let outcome = Leaf::new(&mut vm).quittable(|cx| cx.assoc_string(long_key, exact_list, false));
        assert!(matches!(outcome, Err(Fault::Signal(cond, _)) if cond == quit));
        let _ = Value::NIL;
    }
}
