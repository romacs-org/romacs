//! editfns.c `Fsubst_char_in_region`: same-width characters rewritten in
//! place inside `modify_text`'s bracket (`prims/subst_char.rs`), each recorded
//! as `record_change` does unless NOUNDO.
use super::casing::char_offsets;
use super::charset::character;
use super::{Fault, Leaf, Value};
use crate::coordinates::{ByteOffset, CharOffset};
use crate::insdel::integer_octet;
use crate::lstring::BYTE8_OFFSET;
use romacs_store::{BytePiece, Piece, Slice, TextPiece};

/// Byte budget between quit polls while scanning chunks in `find_subst_hits`.
const POLL_BYTES: usize = crate::quit::KERNEL_CHUNK;

/// A character position (1-based) and its GNU internal byte offset.
type SubstHit = (i64, usize);

/// Quittably scanned hits paired with their prebuilt replacement piece.
pub struct SubstPlan {
    pub hits: Vec<SubstHit>,
    span: std::ops::Range<ByteOffset>,
    piece: Piece,
    charge: usize,
}

impl Leaf<'_> {
    /// `validate_region` and the characters' checks, then the `(pos, byte)`
    /// hits of START..END holding FROM, the prebuilt replacement piece, and END.
    /// A unibyte buffer takes only octets, refused even where nothing matches.
    pub fn subst_char_hits(&mut self, start: Value, end: Value, from: Value, to: Value) -> std::result::Result<(Option<SubstPlan>, i64), Fault> {
        let (lo, hi) = self.validate_region(start, end)?;
        let (from_c, to_c) = (character(from)?, character(to)?);
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        let multibyte = self.vm.text_at(index).map_err(Fault::Error)?.multibyte();
        let mut encoded = [0; 5];
        let (needle, width) = if multibyte {
            let from_len = crate::lstring::char_string(from_c, &mut [0; 5]);
            let to_len = crate::lstring::char_string(to_c, &mut encoded);
            if from_len != to_len {
                return Err(Fault::Error("Characters in \u{2018}subst-char-in-region\u{2019} have different byte-lengths".into()));
            }
            (from_c, to_len)
        } else {
            let byte = integer_octet(from_c).map_err(Fault::Error)?;
            encoded[0] = integer_octet(to_c).map_err(Fault::Error)?;
            (u32::from(byte), 1)
        };
        let span = char_offsets(lo, hi)?;
        let hits = self.find_subst_hits(index, lo, span, needle, multibyte)?;
        let (Some(&(_, first_byte)), Some(&(_, last_byte))) = (hits.first(), hits.last()) else {
            return Ok((None, hi));
        };
        let byte_span = ByteOffset(first_byte)..ByteOffset(last_byte + width);
        let piece = self.build_subst_piece(index, &hits, first_byte, last_byte + width, &encoded[..width], multibyte)?;
        let charge = if from_c == to_c { 0 } else { hits.len().saturating_mul(2 * width) };
        Ok((Some(SubstPlan { hits, span: byte_span, piece, charge }), hi))
    }

    /// A quit during this scan leaves the buffer untouched.
    fn find_subst_hits(
        &mut self,
        index: usize,
        lo: i64,
        span: std::ops::Range<usize>,
        from: u32,
        multibyte: bool,
    ) -> std::result::Result<Vec<SubstHit>, Fault> {
        if span.is_empty() { return Ok(Vec::new()); }
        let (mut cur_byte, byte_end) = {
            let text = self.vm.text_at(index).map_err(Fault::Error)?;
            let start = text.byte_of_char(CharOffset(span.start)).map_err(Fault::Error)?.0;
            let end = text.byte_of_char(CharOffset(span.end)).map_err(Fault::Error)?.0;
            (start, end)
        };
        let mut char_pos = lo;
        let mut hits = Vec::new();
        while cur_byte < byte_end {
            let mut scanned = 0usize;
            {
                let text = self.vm.text_at(index).map_err(Fault::Error)?;
                let chunks = text.store_text().chunks(cur_byte..byte_end)
                    .map_err(|e| Fault::Error(format!("{e:?}")))?;
                for (slice, chunk_start) in chunks {
                    let gnu_len = scan_slice(slice, multibyte, from, chunk_start, &mut char_pos, &mut hits);
                    cur_byte = chunk_start + gnu_len;
                    scanned += gnu_len;
                    if scanned >= POLL_BYTES { break; }
                }
            }
            if scanned >= POLL_BYTES {
                self.native_poll()?;
            }
        }
        Ok(hits)
    }

    /// Build the rewritten piece chunk-by-chunk with quit polling so the
    /// uninterruptible write inside `modify_text`'s bracket only swaps the
    /// prepared chunks into the store.
    fn build_subst_piece(
        &mut self,
        index: usize,
        hits: &[SubstHit],
        first_byte: usize,
        end_byte: usize,
        replacement: &[u8],
        multibyte: bool,
    ) -> std::result::Result<Piece, Fault> {
        let mut cur_byte = first_byte;
        let mut hit_idx = 0usize;
        let mut pieces = Vec::new();
        while cur_byte < end_byte {
            let mut built = 0usize;
            {
                let text = self.vm.text_at(index).map_err(Fault::Error)?;
                let chunks = text.store_text().chunks(cur_byte..end_byte)
                    .map_err(|e| Fault::Error(format!("{e:?}")))?;
                for (slice, chunk_start) in chunks {
                    let mut buf = slice_internal_buf(&text, slice, chunk_start, multibyte)?;
                    let chunk_end = chunk_start + buf.len();
                    let start_hit = hit_idx;
                    while hit_idx < hits.len() && hits[hit_idx].1 < chunk_end {
                        hit_idx += 1;
                    }
                    substitute_hits(&mut buf, chunk_start, &hits[start_hit..hit_idx], replacement);
                    let piece: Piece = if multibyte {
                        TextPiece::from_internal(buf)
                            .map_err(|e| Fault::Error(format!("{e:?}")))?
                            .into()
                    } else {
                        BytePiece::from_raw(buf).into()
                    };
                    pieces.push(piece);
                    built += chunk_end - chunk_start;
                    cur_byte = chunk_end;
                    if built >= POLL_BYTES { break; }
                }
            }
            if built >= POLL_BYTES {
                self.native_poll()?;
            }
        }
        Piece::concat(pieces).map_err(|e| Fault::Error(crate::text::edit_error(&e)))
    }

    /// `modify_text`'s tail for a change of POS..END once its hooks ran: the
    /// first-change entry (none with NOUNDO, which turns undo off) and the
    /// modification count, which NOUNDO keeps from marking the buffer.
    pub fn modify_text_tail(&mut self, pos: i64, end: i64, noundo: bool) -> std::result::Result<(), Fault> {
        let count = char_offsets(pos, end)?.len();
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        let buffer = self.current_buffer()?;
        if !noundo && !self.vm.buffer_state(buffer).map_err(Fault::Error)?.modified() {
            self.vm.record_first_change().map_err(Fault::Error)?;
        }
        let mut target = self.vm.text_at_mut(index).map_err(Fault::Error)?;
        let state = target.state_mut();
        state.record_text_change(count);
        if noundo { state.modification.keep_unmodified(); }
        Ok(())
    }

    /// The rewrite of each character in PLAN to its prebuilt replacement piece,
    /// recorded as a deletion and an insertion (`record_change`) unless
    /// NOUNDO or `buffer-undo-list` is `t`: the records first, each reading
    /// the character it replaces, then one store overwrite from the first hit
    /// to the last, as casing writes a region, which tree-sitter takes as one edit.
    pub fn subst_char_write(&mut self, plan: SubstPlan, noundo: bool) -> std::result::Result<(), Fault> {
        let index = self.vm.buffer_index().map_err(Fault::Error)?;
        if !noundo && self.vm.undo_list_of(index) != Value::TRUE {
            // NOPOLL: the hits' records; inside modify_text's bracket, which a
            // quit would leave without its after-change call.
            for &(at, _) in &plan.hits {
                self.vm.record_change(index, at).map_err(Fault::Error)?;
            }
        }
        let mut target = self.vm.text_at_mut(index).map_err(Fault::Error)?;
        target.overwrite_piece(plan.span, plan.piece, plan.charge).map_err(Fault::Error)?;
        self.vm.display_state.version += 1;
        Ok(())
    }
}

#[inline]
fn to_i64(n: usize) -> i64 {
    i64::try_from(n).unwrap_or(i64::MAX)
}

#[inline]
fn count_utf8_chars(bytes: &[u8]) -> usize {
    bytes.iter().filter(|&&b| (b & 0xc0) != 0x80).count()
}

#[inline]
fn count_high_bytes(bytes: &[u8]) -> usize {
    bytes.iter().filter(|&&b| b >= 0x80).count()
}

fn scan_slice(
    slice: Slice<'_>,
    multibyte: bool,
    from: u32,
    chunk_start: usize,
    char_pos: &mut i64,
    hits: &mut Vec<SubstHit>,
) -> usize {
    if !multibyte {
        let bytes = slice.as_bytes();
        let base = *char_pos;
        for idx in memchr::memchr_iter(from.to_le_bytes()[0], bytes) {
            hits.push((base + to_i64(idx), chunk_start + idx));
        }
        *char_pos = base + to_i64(bytes.len());
        return bytes.len();
    }
    match slice {
        Slice::Utf8(s) => scan_utf8(s, from, chunk_start, char_pos, hits),
        Slice::Raw(bytes) => scan_raw_multibyte(bytes, from, chunk_start, char_pos, hits),
        Slice::Verbatim(bytes) => scan_verbatim(bytes, from, chunk_start, char_pos, hits),
    }
}

fn scan_utf8(s: &str, from: u32, chunk_start: usize, char_pos: &mut i64, hits: &mut Vec<SubstHit>) -> usize {
    let bytes = s.as_bytes();
    if from < 128 {
        let target = from.to_le_bytes()[0];
        if bytes.is_ascii() {
            let base = *char_pos;
            for idx in memchr::memchr_iter(target, bytes) {
                hits.push((base + to_i64(idx), chunk_start + idx));
            }
            *char_pos = base + to_i64(bytes.len());
            return bytes.len();
        }
        return scan_utf8_needle(bytes, &[target], chunk_start, char_pos, hits);
    }
    if bytes.is_ascii() {
        *char_pos += to_i64(bytes.len());
        return bytes.len();
    }
    let Some(ch) = char::from_u32(from) else {
        *char_pos += to_i64(count_utf8_chars(bytes));
        return bytes.len();
    };
    let mut buf = [0u8; 4];
    let needle = ch.encode_utf8(&mut buf).as_bytes();
    scan_utf8_needle(bytes, needle, chunk_start, char_pos, hits)
}

fn scan_utf8_needle(bytes: &[u8], needle: &[u8], chunk_start: usize, char_pos: &mut i64, hits: &mut Vec<SubstHit>) -> usize {
    let mut cur = *char_pos;
    let mut prev = 0usize;
    let first = needle[0];
    for idx in memchr::memchr_iter(first, bytes) {
        if needle.len() > 1 && !bytes[idx..].starts_with(needle) { continue; }
        cur += to_i64(count_utf8_chars(&bytes[prev..idx]));
        hits.push((cur, chunk_start + idx));
        prev = idx;
    }
    *char_pos = cur + to_i64(count_utf8_chars(&bytes[prev..]));
    bytes.len()
}

fn scan_raw_multibyte(bytes: &[u8], from: u32, chunk_start: usize, char_pos: &mut i64, hits: &mut Vec<SubstHit>) -> usize {
    let target = if from < 128 {
        Some(from.to_le_bytes()[0])
    } else if (BYTE8_OFFSET + 0x80..=BYTE8_OFFSET + 0xff).contains(&from) {
        Some((from - BYTE8_OFFSET).to_le_bytes()[0])
    } else {
        None
    };
    let base = *char_pos;
    *char_pos = base + to_i64(bytes.len());
    let Some(target) = target else {
        return bytes.len() + count_high_bytes(bytes);
    };
    let mut gnu_off = chunk_start;
    let mut prev = 0usize;
    for idx in memchr::memchr_iter(target, bytes) {
        gnu_off += (idx - prev) + count_high_bytes(&bytes[prev..idx]);
        hits.push((base + to_i64(idx), gnu_off));
        prev = idx;
    }
    gnu_off += (bytes.len() - prev) + count_high_bytes(&bytes[prev..]);
    gnu_off - chunk_start
}

fn scan_verbatim(bytes: &[u8], from: u32, chunk_start: usize, char_pos: &mut i64, hits: &mut Vec<SubstHit>) -> usize {
    let mut off = 0usize;
    while off < bytes.len() {
        let (ch, width) = crate::lstring::string_char(&bytes[off..]);
        if ch == from {
            hits.push((*char_pos, chunk_start + off));
        }
        off += width;
        *char_pos += 1;
    }
    bytes.len()
}

fn slice_internal_buf(
    text: &crate::text_access::TextRef<'_>,
    slice: Slice<'_>,
    chunk_start: usize,
    multibyte: bool,
) -> std::result::Result<Vec<u8>, Fault> {
    if !multibyte {
        return Ok(slice.as_bytes().to_vec());
    }
    match slice {
        Slice::Utf8(s) => Ok(s.as_bytes().to_vec()),
        Slice::Verbatim(bytes) => Ok(bytes.to_vec()),
        Slice::Raw(bytes) => {
            let gnu_len = bytes.len() + count_high_bytes(bytes);
            text.internal_bytes(ByteOffset(chunk_start)..ByteOffset(chunk_start + gnu_len))
                .map(std::borrow::Cow::into_owned)
                .map_err(Fault::Error)
        }
    }
}

/// BYTES, the text from BASE to the end of the last hit, with the character
/// at each of HITS replaced by REPLACEMENT, as many bytes long.
fn substitute_hits(bytes: &mut [u8], base: usize, hits: &[SubstHit], replacement: &[u8]) {
    if replacement.len() == 1 {
        let byte = replacement[0];
        // NOPOLL: the hits once, inside modify_text's bracket.
        for &(_, byte_off) in hits {
            bytes[byte_off - base] = byte;
        }
    } else {
        // NOPOLL: the hits once, inside modify_text's bracket.
        for &(_, byte_off) in hits {
            let at = byte_off - base;
            bytes[at..at + replacement.len()].copy_from_slice(replacement);
        }
    }
}

#[cfg(test)]
mod tests {
    use crate::Vm;

    #[test]
    fn unibyte_substitution_checks_both_octets_before_any_change() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        for args in ["384 255", "128 511", "128 ?α", "98 ?α", "384 511", "384 255 t", "128 ?α t"] {
            let form = format!("
                (with-temp-buffer
                  (set-buffer-multibyte nil)
                  (setq buffer-undo-list nil)
                  (insert (unibyte-string 128 97 128))
                  (goto-char 2)
                  (let ((calls 0) (tick (buffer-modified-tick)) (undo buffer-undo-list))
                    (set (make-local-variable 'before-change-functions)
                         (list (lambda (_a _b) (setq calls (1+ calls)))))
                    (set (make-local-variable 'after-change-functions)
                         (list (lambda (_a _b _n) (setq calls (1+ calls)))))
                    (list (condition-case err (subst-char-in-region 4 1 {args})
                            (error (car (cdr err))))
                          calls (eq undo buffer-undo-list) (= tick (buffer-modified-tick))
                          (point) (append (buffer-string) nil))))");
            let got = vm.eval_source(&form)?.display()?;
            assert!(got.contains("encode-coding-string") && got.ends_with(" 0 t t 2 (128 97 128))"), "{args}: {got}");
        }
        Ok(())
    }

    #[test]
    fn unibyte_substitution_accepts_octets_and_byte8() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        let got = vm.eval_source("
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert (unibyte-string 128 97 128))
              (setq buffer-undo-list nil)
              (subst-char-in-region 4 1 128 255)
              (let ((changed (append (buffer-string) nil)) (undo buffer-undo-list))
                (set-buffer-modified-p nil)
                (subst-char-in-region 2 1 #x3fffff #x3fff80 t)
                (list changed (consp undo) (eq undo buffer-undo-list) (buffer-modified-p)
                      (append (buffer-string) nil))))")?;
        assert_eq!(got.display()?, "((255 97 255) t t nil (128 97 255))");
        Ok(())
    }

    /// The hook leaves the bytes 195 131, so 195 still matches: the rescan
    /// refuses a wide TOCHAR and writes an octet as one byte, not as `ÿ`.
    #[test]
    fn substitution_rechecks_octets_when_a_hook_changes_the_buffer_encoding() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        for (to, refused, state) in [("?α", true, " t (195 131))"), ("255", false, " nil (255 131))")] {
            let form = format!(r#"
                (with-temp-buffer
                  (insert "Ã")
                  (let (tick)
                    (set (make-local-variable 'before-change-functions)
                         (list (lambda (_a _b)
                                 (set-buffer-multibyte nil)
                                 (setq tick (buffer-modified-tick)))))
                    (list (condition-case err (subst-char-in-region 1 2 195 {to})
                            (error (car (cdr err))))
                          (= tick (buffer-modified-tick)) (append (buffer-string) nil))))"#);
            let got = vm.eval_source(&form)?.display()?;
            assert!(got.contains("encode-coding-string") == refused && got.ends_with(state), "{to}: {got}");
        }
        Ok(())
    }

    #[test]
    fn validate_region_precedes_character_and_table_checks() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        for form in [
            "(subst-char-in-region 0 1 nil nil)",
            "(translate-region-internal 0 1 nil)",
            "(subst-char-in-region 400000000000000000000000 1 ?x ?y)",
            "(translate-region-internal 400000000000000000000000 1 nil)",
            "(with-temp-buffer (set-buffer-multibyte nil) (subst-char-in-region 0 1 384 511))",
        ] {
            let check = format!("(condition-case nil {form} (args-out-of-range t))");
            assert!(vm.eval_source(&check)?.is_t(), "{form}");
        }
        Ok(())
    }

    #[test]
    fn multibyte_sparse_dense_and_raw_hits_preserve_coordinates() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        // Mixed ASCII + UTF-8 + sub-region bounds + multibyte raw-byte substitution.
        let ok = vm.eval_source(r#"
            (and
              (with-temp-buffer
                (insert "aλbλcλd")
                (subst-char-in-region 2 7 ?λ ?Ω)
                (string= (buffer-string) "aΩbΩcΩd"))
              (with-temp-buffer
                (insert "λaλaλaλ")
                (subst-char-in-region 3 6 ?a ?Z)
                (string= (buffer-string) "λaλZλaλ"))
              (with-temp-buffer
                (insert (make-string 5000 ?x) "λ" (make-string 5000 ?x))
                (subst-char-in-region 1 (point-max) ?x ?y)
                (string= (buffer-string) (concat (make-string 5000 ?y) "λ" (make-string 5000 ?y))))
              (with-temp-buffer
                (insert (string-to-multibyte (unibyte-string 97 128 98 128 99)))
                (subst-char-in-region 1 (point-max) #x3fff80 #x3fff81)
                (equal (vconcat (buffer-string)) [97 #x3fff81 98 #x3fff81 99]))
              ;; Shared UTF-8 lead byte (λ=0xCE 0xBB vs μ=0xCE 0xBC): must not match μ.
              (with-temp-buffer
                (insert "μλμλμ")
                (subst-char-in-region 1 (point-max) ?λ ?Ω)
                (string= (buffer-string) "μΩμΩμ"))
              ;; All-raw Slice::Raw chunk with an even number of raw bytes before the hit:
              ;; dropping high-byte width lands on valid char boundary #x3fff82 instead of #x3fff80,
              ;; corrupting buffer contents so `equal` returns nil rather than a range error.
              (with-temp-buffer
                (set-buffer-multibyte nil)
                (insert (unibyte-string 129 130 128))
                (set-buffer-multibyte t)
                (subst-char-in-region 1 (point-max) #x3fff80 #x3fff83 t)
                (equal (vconcat (buffer-string))
                       [#x3fff81 #x3fff82 #x3fff83]))
              (with-temp-buffer
                (set-buffer-multibyte nil)
                (insert (unibyte-string 129 130 129 128 130 128))
                (set-buffer-multibyte t)
                (subst-char-in-region 1 (point-max) #x3fff80 #x3fff83)
                (equal (vconcat (buffer-string))
                       [#x3fff81 #x3fff82 #x3fff81 #x3fff83 #x3fff82 #x3fff83]))
              (with-temp-buffer
                (insert "hello")
                (set-buffer-modified-p nil)
                (subst-char-in-region 1 (point-max) ?z ?q)
                (and (string= (buffer-string) "hello") (not (buffer-modified-p)))))"#)?;
        assert!(ok.is_t());
        Ok(())
    }

    #[test]
    fn noundo_vs_undo_enabled_vs_disabled_undo_semantics() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        let ok = vm.eval_source(r#"
            (and
              ;; noundo = t skips undo recording (and single-char edit keeps unmodified)
              (with-temp-buffer
                (insert "ababa")
                (setq buffer-undo-list nil)
                (set-buffer-modified-p nil)
                (subst-char-in-region 1 (point-max) ?a ?X t)
                (and (string= (buffer-string) "XbXbX")
                     (null buffer-undo-list)))
              (with-temp-buffer
                (insert "a")
                (setq buffer-undo-list nil)
                (set-buffer-modified-p nil)
                (subst-char-in-region 1 2 ?a ?X t)
                (and (string= (buffer-string) "X")
                     (null buffer-undo-list)
                     (not (buffer-modified-p))))
              ;; undo enabled (buffer-undo-list nil) records per-hit entries and marks modified
              (with-temp-buffer
                (insert "ababa")
                (setq buffer-undo-list nil)
                (set-buffer-modified-p nil)
                (subst-char-in-region 1 (point-max) ?a ?X nil)
                (and (string= (buffer-string) "XbXbX")
                     (consp buffer-undo-list)
                     (>= (length buffer-undo-list) 6)
                     (buffer-modified-p)))
              ;; buffer-undo-list t with noundo = nil skips recording while marking modified
              (with-temp-buffer
                (insert "ababa")
                (setq buffer-undo-list t)
                (set-buffer-modified-p nil)
                (subst-char-in-region 1 (point-max) ?a ?X nil)
                (and (string= (buffer-string) "XbXbX")
                     (eq buffer-undo-list t)
                     (buffer-modified-p))))"#)?;
        assert!(ok.is_t());
        Ok(())
    }

    #[test]
    fn subst_char_records_text_edit_for_treesit() -> crate::Result<()> {
        let mut vm = Vm::new();
        vm.install_lisp_prelude()?;
        vm.eval_source(r#"(set-buffer (get-buffer-create "*subst-ts*")) (insert "int a; int b;")"#)?;
        let index = vm.buffer_index()?;
        let before = match vm.text_at(index)? {
            crate::text_access::TextRef::Multibyte(b) => b.edits_revision(),
            crate::text_access::TextRef::Unibyte(_) => panic!("expected multibyte buffer"),
        };
        vm.eval_source("(subst-char-in-region 1 14 ?i ?=)")?;
        let after = match vm.text_at(index)? {
            crate::text_access::TextRef::Multibyte(b) => b.edits_revision(),
            crate::text_access::TextRef::Unibyte(_) => panic!("expected multibyte buffer"),
        };
        assert!(after > before, "subst-char-in-region must record edit via Text::ts_record");
        assert!(vm.eval_source(r#"(string= (buffer-string) "=nt a; =nt b;")"#)?.is_t());
        Ok(())
    }
}
