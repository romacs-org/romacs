//! GNU decompress.c: zlib-available-p and zlib-decompress-region. zlib's
//! inflate with `MAX_WBITS` + 32 (gzip or zlib framing, detected) is the
//! framing parsed here around flate2's raw DEFLATE, so consumption and
//! partial output follow zlib's: a truncated stream keeps what it decoded
//! and leaves no input unread; a bad header stops where zlib stops.
use super::change::{self, Resume, position};
use super::insdel::with_half;
use super::{Fault, Leaf, Next, Step, Value};

const STEP_BYTES: usize = 16 * 1024;
const BOUNDED_CHUNK: usize = 64 * 1024;

defsubr! { name = "zlib-available-p", gnu = "decompress.c:202", effect = Pure,
fn zlib_available_p(_cx) -> Value { Value::TRUE }}

// decompress.c:223. The decompressed bytes go in after the region and the
// region is then deleted, one change for the hooks (romacs--decompressed in
// lisp/vm/insdel.el); point returns to where it was, clipped to the new
// end, however the hooks exit. On failure the region stays and the value
// is nil, or with ALLOW-PARTIAL the decoded part replaces it and the value
// is the count of unread bytes.
defsubr! { name = "zlib-decompress-region", gnu = "decompress.c:223", effect = Global,
fn zlib_decompress_region(cx, start: Value, end: Value; optional allow_partial: Value) -> Next {
    let (from, to) = cx.validate_region(start, end)?;
    if cx.buffer_multibyte()? {
        return Err(Fault::Error("This function can be called only in unibyte buffers".into()));
    }
    let text = cx.region_text(from, to)?;
    let input_len = cx.string_ref(text).ok_or_else(|| Fault::Wrong("stringp", text))?.bytes().len();
    let inflated = cx.quittable(|cx| inflate_polled(cx, text))?;
    let (result, replacement) = if inflated.complete { (Value::TRUE, cx.make_string(inflated.out, false)) }
        else if allow_partial != Value::NIL {
            (super::checked_fixnum(input_len - inflated.consumed)?, cx.make_string(inflated.out, false))
        } else { (Value::NIL, Value::NIL) };
    with_half(cx, &[Value::expect_fixnum(from), Value::expect_fixnum(to), replacement, result], |cx, _, args| {
        Ok(Step::Call { f: cx.intern("romacs--decompressed"), args: args.to_vec(), then: super::RETURNED, saved: vec![] })
    })
}}

// zlib-decompress-region's modify_text of FROM..TO: the before entry, then
// the modification bookkeeping, which GNU does even when decompression
// fails. The value is the overlay hooks found, for
// `romacs--decompress-change'.
defsubr! { name = "romacs--decompress-prepare", gnu = "decompress.c:263", effect = Global,
fn decompress_prepare(cx, from: Value, to: Value) -> Next {
    let (start, end) = (position(from)?, position(to)?);
    let prepared = cx.prepare_change(start, end)?;
    change::before_then(cx, start, end, None, &prepared, Resume::DecompressModify, &[from, to])
}}

/// The before entry's continuation: [PRESERVE, OVERLAYS, FROM, TO].
pub(super) fn modified(cx: &mut Leaf<'_>, _: Value, resumed: &[Value]) -> Next {
    cx.modify_text(position(resumed[2])?, position(resumed[3])?)?;
    Ok(Step::Done(resumed[1]))
}

// Then, with point at TO, the bytes TEXT inserted there (markers at TO
// stay before them unless they advance) and FROM..TO deleted, and
// signal_after_change with OVERLAYS, `romacs--decompress-prepare''s value.
// A nil TEXT changes nothing, but the after hooks still balance the before
// hooks, as GNU's unwind's do.
defsubr! { name = "romacs--decompress-change", gnu = "decompress.c:263", effect = Global,
fn decompress_change(cx, from: Value, to: Value, text: Value, overlays: Value) -> Next {
    let (from, to) = (position(from)?, position(to)?);
    cx.goto_char_position(to)?;
    let changed_end = if text == Value::NIL { to } else {
        let inserted = if cx.string_chars(text) == Some(0) { 0 } else { cx.insert_change(text, false, false)? };
        cx.goto_char_position(to)?;
        cx.delete_change(from, to, false)?;
        from + inserted
    };
    change::after_then(cx, from, changed_end, to - from, overlays, Resume::Nil, &[])
}}

/// inflate's work on one input: the bytes it produced, the input bytes it
/// read, and whether it reached `Z_STREAM_END`.
struct Inflated { out: Vec<u8>, consumed: usize, complete: bool }

/// Where a framing header leaves inflate.
enum Header {
    /// The DEFLATE data starts here.
    Body(usize),
    /// The input ends inside the header: zlib read it all and waits.
    Short,
    /// zlib refuses the header after reading this many bytes.
    Bad(usize),
}

struct Adler32 { a: u32, b: u32 }

impl Adler32 {
    fn new() -> Self { Self { a: 1, b: 0 } }

    fn update(&mut self, bytes: &[u8]) {
        for chunk in bytes.chunks(5552) {
            for &byte in chunk {
                self.a += u32::from(byte);
                self.b += self.a;
            }
            self.a %= 65521;
            self.b %= 65521;
        }
    }

    fn sum(&self) -> u32 { self.b << 16 | self.a }
}

enum Checksum {
    Gzip(flate2::Crc),
    Zlib(Adler32),
}

impl Checksum {
    fn new(gzip: bool) -> Self {
        if gzip { Self::Gzip(flate2::Crc::new()) } else { Self::Zlib(Adler32::new()) }
    }

    fn update(&mut self, bytes: &[u8]) {
        match self {
            Self::Gzip(crc) => crc.update(bytes),
            Self::Zlib(adler) => adler.update(bytes),
        }
    }

    fn trailer(&self) -> ([u8; 4], Option<[u8; 4]>) {
        match self {
            // RFC 1952 ISIZE is the uncompressed length modulo 2^32.
            Self::Gzip(crc) => (crc.sum().to_le_bytes(), Some(crc.amount().to_le_bytes())),
            Self::Zlib(adler) => (adler.sum().to_be_bytes(), None),
        }
    }
}

enum StepOutcome {
    Continue,
    StreamEnd(usize),
    Stopped(usize),
}

struct InflateState {
    raw: flate2::Decompress,
    out: Vec<u8>,
    scratch: Vec<u8>,
    checksum: Checksum,
    start: usize,
    read: usize,
}

impl InflateState {
    fn start(input: &[u8]) -> Result<Self, Inflated> {
        let gzip = input.starts_with(&[0x1f, 0x8b]);
        let start = match if gzip { gzip_header(input) } else { zlib_header(input) } {
            Header::Body(at) => at,
            Header::Short => return Err(Inflated { out: Vec::new(), consumed: input.len(), complete: false }),
            Header::Bad(at) => return Err(Inflated { out: Vec::new(), consumed: at, complete: false }),
        };
        Ok(Self {
            raw: flate2::Decompress::new(false),
            out: Vec::new(),
            scratch: Vec::new(),
            checksum: Checksum::new(gzip),
            start,
            read: 0,
        })
    }

    fn step(&mut self, input: &[u8]) -> Result<StepOutcome, Fault> {
        let body = &input[self.start..];
        let oom = |_| Fault::Error("Memory exhausted".into());
        if self.scratch.is_empty() && self.out.len() < BOUNDED_CHUNK {
            self.out.try_reserve(STEP_BYTES).map_err(oom)?;
            if self.out.capacity() - self.out.len() <= BOUNDED_CHUNK {
                let wrote = self.out.len();
                let status = self.raw.decompress_vec(&body[self.read..], &mut self.out, flate2::FlushDecompress::None);
                let produced = self.out.len() - wrote;
                if produced > 0 { self.checksum.update(&self.out[wrote..]); }
                return Ok(self.classify(&status, input.len(), produced));
            }
        }
        if self.scratch.is_empty() {
            self.scratch.try_reserve_exact(BOUNDED_CHUNK).map_err(oom)?;
            self.scratch.resize(BOUNDED_CHUNK, 0);
        }
        let before = self.raw.total_out();
        let status = self.raw.decompress(&body[self.read..], &mut self.scratch, flate2::FlushDecompress::None);
        let produced = usize::try_from(self.raw.total_out() - before).unwrap_or(0);
        if produced > 0 {
            self.checksum.update(&self.scratch[..produced]);
            self.out.try_reserve(produced).map_err(oom)?;
            self.out.extend_from_slice(&self.scratch[..produced]);
        }
        Ok(self.classify(&status, input.len(), produced))
    }

    fn classify(
        &mut self,
        status: &Result<flate2::Status, flate2::DecompressError>,
        input_len: usize,
        produced: usize,
    ) -> StepOutcome {
        // The decoder consumes only this member's input slice.
        let Ok(next) = usize::try_from(self.raw.total_in()) else {
            return StepOutcome::Stopped(input_len);
        };
        match status {
            Ok(flate2::Status::StreamEnd) => StepOutcome::StreamEnd(self.start + next),
            Ok(_) if next == self.read && produced == 0 => StepOutcome::Stopped(input_len),
            Ok(_) => {
                self.read = next;
                StepOutcome::Continue
            }
            Err(_) => StepOutcome::Stopped(self.start + next),
        }
    }

    fn finish(self, input: &[u8], mut at: usize) -> Inflated {
        // A trailer field is checked only after it has been consumed in full.
        let (checksum, size) = self.checksum.trailer();
        for check in std::iter::once(checksum).chain(size) {
            let Some(field) = input.get(at..at + 4) else {
                return Inflated { out: self.out, consumed: input.len(), complete: false };
            };
            at += 4;
            if field != check {
                return Inflated { out: self.out, consumed: at, complete: false };
            }
        }
        Inflated { out: self.out, consumed: at, complete: true }
    }
}

/// Inflate TEXT while dropping its borrow between bounded chunks so `native_poll`
/// can quit without copying the input bytes.
fn inflate_polled(cx: &mut Leaf<'_>, text: Value) -> Result<Inflated, Fault> {
    let mut state = {
        let view = cx.string_ref(text).ok_or_else(|| Fault::Wrong("stringp", text))?;
        match InflateState::start(view.bytes()) {
            Ok(state) => state,
            Err(early) => return Ok(early),
        }
    };
    loop {
        let outcome = {
            let view = cx.string_ref(text).ok_or_else(|| Fault::Wrong("stringp", text))?;
            state.step(view.bytes())?
        };
        match outcome {
            StepOutcome::Continue => cx.native_poll()?,
            StepOutcome::StreamEnd(at) => {
                let view = cx.string_ref(text).ok_or_else(|| Fault::Wrong("stringp", text))?;
                return Ok(state.finish(view.bytes(), at));
            }
            StepOutcome::Stopped(consumed) => {
                return Ok(Inflated { out: state.out, consumed, complete: false });
            }
        }
    }
}

/// RFC 1950's two header bytes, then a preset dictionary's id, which zlib
/// asks for (`Z_NEED_DICT`) instead of inflating.
fn zlib_header(input: &[u8]) -> Header {
    let [cmf, flg, ..] = *input else { return Header::Short };
    if (u16::from(cmf) << 8 | u16::from(flg)) % 31 != 0 || cmf & 0x0f != 8 || (cmf >> 4) + 8 > 15 {
        return Header::Bad(2);
    }
    if flg & 0x20 == 0 { return Header::Body(2); }
    if input.len() < 6 { Header::Short } else { Header::Bad(6) }
}

/// RFC 1952's member header: magic, method and flags, then the optional
/// extra field, name, comment and header CRC.
fn gzip_header(input: &[u8]) -> Header {
    let [_, _, method, flags, ..] = *input else { return Header::Short };
    if method != 8 || flags & 0xe0 != 0 { return Header::Bad(4); }
    let mut at = 10;
    if input.len() < at { return Header::Short; }
    if flags & 0x04 != 0 {
        let Some(len) = input.get(at..at + 2) else { return Header::Short };
        at += 2 + usize::from(u16::from_le_bytes([len[0], len[1]]));
        if input.len() < at { return Header::Short; }
    }
    for flag in [0x08, 0x10] {
        if flags & flag != 0 {
            let Some(nul) = input[at..].iter().position(|&b| b == 0) else { return Header::Short };
            at += nul + 1;
        }
    }
    if flags & 0x02 != 0 {
        let Some(field) = input.get(at..at + 2) else { return Header::Short };
        let mut crc = flate2::Crc::new();
        crc.update(&input[..at]);
        if u16::from_le_bytes([field[0], field[1]]) != (crc.sum() & 0xffff) as u16 { return Header::Bad(at + 2); }
        at += 2;
    }
    Header::Body(at)
}

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::{Compression, write::{GzEncoder, ZlibEncoder}};
    use std::io::Write;

    fn inflate(input: &[u8]) -> Inflated {
        let mut state = match InflateState::start(input) {
            Ok(state) => state,
            Err(early) => return early,
        };
        loop {
            match state.step(input).unwrap_or_else(|_| panic!("inflate step failed")) {
                StepOutcome::Continue => {}
                StepOutcome::StreamEnd(at) => return state.finish(input, at),
                StepOutcome::Stopped(consumed) => return Inflated { out: state.out, consumed, complete: false },
            }
        }
    }

    #[test]
    fn inflate_accounts_for_partial_and_corrupt_trailers() {
        // zlib and gzip members containing "abc", each followed by "nxt".
        for member in [
            &b"\x78\x9cKLJ\x06\0\x02M\x01\x27nxt"[..],
            &b"\x1f\x8b\x08\0\0\0\0\0\x02\xffKLJ\x06\0\xc2A$5\x03\0\0\0nxt"[..],
        ] {
            let end = member.len() - 3;
            let full = inflate(member);
            assert!(full.complete);
            assert_eq!(full.out, b"abc");
            assert_eq!(full.consumed, end);

            let truncated = inflate(&member[..end - 1]);
            assert!(!truncated.complete);
            assert_eq!(truncated.out, b"abc");
            assert_eq!(truncated.consumed, end - 1);

            let mut damaged = member.to_vec();
            damaged[end - 1] ^= 1;
            let bad = inflate(&damaged);
            assert!(!bad.complete);
            assert_eq!(bad.out, b"abc");
            assert_eq!(bad.consumed, end);
        }
    }

    #[test]
    fn multi_chunk_incremental_checksum_matches_both_framings() {
        let payload: Vec<u8> = (0..200_000u32).map(|i| i.wrapping_mul(31).to_le_bytes()[0]).collect();
        let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
        gz.write_all(&payload).unwrap();
        let gz_bytes = gz.finish().unwrap();

        let mut zl = ZlibEncoder::new(Vec::new(), Compression::fast());
        zl.write_all(&payload).unwrap();
        let zl_bytes = zl.finish().unwrap();

        for encoded in [&gz_bytes, &zl_bytes] {
            let full = inflate(encoded);
            assert!(full.complete);
            assert_eq!(full.out, payload);
            assert_eq!(full.consumed, encoded.len());

            let mut bad_trailer = encoded.clone();
            let last = bad_trailer.len() - 1;
            bad_trailer[last] ^= 0x80;
            let bad = inflate(&bad_trailer);
            assert!(!bad.complete);
            assert_eq!(bad.out, payload);
            assert_eq!(bad.consumed, encoded.len());
        }
    }

    #[test]
    fn quit_signal_interrupts_large_decompress_leaving_buffer_unmodified() {
        let payload = vec![b'A'; 512 * 1024];
        let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
        gz.write_all(&payload).unwrap();
        let gz_bytes = gz.finish().unwrap();

        let mut vm = crate::Vm::new();
        vm.install_lisp_prelude().unwrap();
        let signal = std::sync::Arc::new(crate::quit::QuitSignal::new());
        vm.share_quit_signal(signal.clone());
        vm.enter_busy();

        let raw = vm.make_lisp_string(gz_bytes, false);
        vm.eval_source("(set-buffer-multibyte nil)").unwrap();
        let slot = vm.slot("test-gz-data");
        vm.set_var(slot, raw);
        let end = vm.eval_source_raw("(progn (insert test-gz-data) (set-buffer-modified-p nil) (point-max))").unwrap();
        assert!(signal.interrupt(), "busy evaluator takes the press");
        let Err(err) = super::zlib_decompress_region(&mut Leaf::new(&mut vm), Value::expect_fixnum(1), end, Value::TRUE) else {
            panic!("expected quit signal from zlib-decompress-region");
        };
        let quit_sym = vm.intern("quit");
        assert!(matches!(err, Fault::Signal(sym, _) if sym == quit_sym), "expected quit signal");
        vm.mutator.propagated_escape = None;
        vm.mutator.quit_ends();
        let intact = vm.eval_source("(and (equal (buffer-string) test-gz-data) (not (buffer-modified-p)))").unwrap();
        assert!(intact.is_t(), "interrupted decompress must leave buffer unmodified");
    }

    #[test]
    fn lisp_zlib_decompress_region_valid_corrupt_truncated_and_allow_partial() {
        let mut vm = crate::Vm::new();
        vm.install_lisp_prelude().unwrap();
        for member in [
            &b"\x78\x9cKLJ\x06\0\x02M\x01\x27nxt"[..],
            &b"\x1f\x8b\x08\0\0\0\0\0\x02\xffKLJ\x06\0\xc2A$5\x03\0\0\0nxt"[..],
        ] {
            let end = member.len() - 3;
            let full = vm.make_lisp_string(member.to_vec(), false);
            let trunc = vm.make_lisp_string(member[..end - 1].to_vec(), false);
            let mut bad_bytes = member.to_vec();
            bad_bytes[end - 1] ^= 1;
            let bad = vm.make_lisp_string(bad_bytes, false);
            for (name, val) in [("d-full", full), ("d-trunc", trunc), ("d-bad", bad)] {
                let slot = vm.slot(name);
                vm.set_var(slot, val);
            }
            let ok = vm.eval_source(r#"
                (and
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert d-full)
                    (and (eq (zlib-decompress-region 1 (point-max)) t)
                         (equal (buffer-string) "abc")))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert d-trunc)
                    (and (null (zlib-decompress-region 1 (point-max)))
                         (equal (buffer-string) d-trunc)))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert d-trunc)
                    (and (eq (zlib-decompress-region 1 (point-max) t) 0)
                         (equal (buffer-string) "abc")))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert d-bad)
                    (and (null (zlib-decompress-region 1 (point-max)))
                         (equal (buffer-string) d-bad)))
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert d-bad)
                    (and (eq (zlib-decompress-region 1 (point-max) t) 3)
                         (equal (buffer-string) "abc"))))"#).unwrap();
            assert!(ok.is_t());
        }
    }
}
