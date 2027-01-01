//! Interruptible coding system conversion. See `define` for the Lisp spec,
//! `registry` for storage, and `detect` for system and line-ending selection.
//! The Lisp continuations live in `prims/coding.rs`.
use super::{Fault, Kind, Leaf, Value, coding_safe};
use crate::lstring::StrView;
use crate::prim::Out;
use crate::HashMap;
use romacs_core::file_encoding::{EolMode, encode_internal_slice};

mod category;
mod charset;
mod define;
mod detect;
mod raw;
mod registry;
mod strict;
mod tokens;
mod utf8;

use category::CATEGORY_UTF_16_AUTO;
pub(super) use category::{CATEGORY_RAW_TEXT, CATEGORY_SYSTEMS, CATEGORY_UTF_8_AUTO, CATEGORY_UTF_8_NOSIG, PRIORITIES};
pub(super) use charset::Runs;
use raw::{coding_eol_bytes, decode_raw_bytes};
use strict::Unencodable;
use tokens::{coding_decode_eol, coding_decoded_bytes, coding_encode_eol, coding_eol, coding_source_tokens};
use utf8::{coding_encode_unibyte, coding_utf8_tokens, decode_utf8_plain_fast};

type R<T> = std::result::Result<T, Fault>;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Codec { Utf8, Raw, Utf16, Charset, Iso2022, Mule, ShiftJis, Big5 }

#[derive(Clone, Copy)]
pub(super) struct StringCoding {
    pub(super) name: Value,
    pub(super) spec: Value,
    pub(super) attrs: Value,
    pub(super) eol: Value,
    pub(super) inhibit_eol: bool,
}

pub(super) enum Conversion {
    Detected(Value),
    Stopped,
    Complete {
        coding: Value,
        bytes: Vec<u8>,
        multibyte: bool,
        runs: Vec<CharsetRun>,
        measured: Option<(usize, bool)>,
    },
}

impl Conversion {
    fn plain(coding: Value, bytes: Vec<u8>, multibyte: bool) -> Self {
        Self::Complete { coding, bytes, multibyte, runs: Vec::new(), measured: None }
    }
}

type ConversionResult = R<Conversion>;

#[derive(Clone, Copy)]
pub(super) enum CodingToken { Byte(u8), Character(u32) }

impl CodingToken {
    /// ASCII stays a byte so the EOL pass can recognize it.
    pub(super) fn decoded(code: u32) -> Self {
        if let Ok(byte @ 0..=127) = u8::try_from(code) { Self::Byte(byte) } else { Self::Character(code) }
    }

    /// GNU's internal raw-byte characters carry the original byte in the
    /// low octet, while regular multibyte characters stay intact.
    fn source(code: u32, multibyte: bool) -> Self {
        if multibyte && code <= crate::lstring::MAX_5_BYTE_CHAR {
            Self::decoded(code)
        } else {
            Self::Byte(code.to_le_bytes()[0])
        }
    }

    pub(super) fn character(self) -> u32 {
        match self {
            Self::Character(code) => code,
            Self::Byte(byte) if byte < 128 => u32::from(byte),
            Self::Byte(byte) => crate::lstring::BYTE8_OFFSET + u32::from(byte),
        }
    }
}

/// A non-ASCII charset's start, end and id. Token decoders count characters.
/// Conversion results and direct decoders count bytes.
pub(super) type CharsetRun = (usize, usize, usize);
pub(super) type Decoded = (Vec<CodingToken>, Vec<CharsetRun>);

/// Only ISO-2022 reads source properties. File writes already have byte
/// bounds, while `encode-coding-region` has Lisp character positions.
#[derive(Clone, Copy)]
pub(super) enum EncodeFrom {
    String(Value),
    BufferBytes { start: usize, end: usize },
    Region { from: i64, to: i64 },
}

/// Items a conversion's pass takes between two looks at the quit probe.
pub(super) const CHUNK: usize = 1 << 14;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Origin { General, File }

struct Converted {
    text: Value,
    coding: Value,
    stream: Option<coding_safe::StreamPass>,
}

/// A conversion's look at the quit probe, once a [`CHUNK`] of a pass; once
/// it says to stop, every pass stops.
pub(super) struct Pass {
    origin: Origin,
    stop: crate::quit::NativeStop,
    stopped: bool,
    pub(super) stream: Option<coding_safe::StreamPass>,
    unencodable: Unencodable,
}

impl Pass {
    pub(super) fn new(stop: crate::quit::NativeStop) -> Self {
        Self { origin: Origin::General, stop, stopped: false, stream: None, unencodable: Unencodable::Substitute }
    }

    /// Whether the pass goes on past this chunk.
    pub(super) fn check(&mut self) -> bool {
        if !self.stopped { self.stopped = self.stop.due(); }
        !self.stopped
    }

    /// Whether a scan at index AT goes on: asked once AT reaches NEXT,
    /// [`CHUNK`] past the last ask.
    pub(super) fn goes_on(&mut self, at: usize, next: &mut usize) -> bool {
        if at < *next { return !self.stopped; }
        *next = at + CHUNK;
        self.check()
    }

    /// Whether TAIL, a character cut short, is left for the next read of a
    /// stream. A control byte past its first is no part of one, and a line
    /// end may have been two bytes.
    pub(super) fn hold(&mut self, tail: impl ExactSizeIterator<Item = CodingToken>) -> bool {
        let len = tail.len();
        let Some(stream) = self.stream.as_mut().filter(|s| !s.last && len <= 4) else { return false };
        if tail.skip(1).any(|token| matches!(token, CodingToken::Byte(0..=0x1F))) { return false; }
        stream.carryover = len;
        true
    }
}

const UNSUPPORTED_CODING: &str = "Romacs VM string conversion for the ";

impl Leaf<'_> {
    /// Valid UTF-8 has the same byte positions in the listing and the Lisp
    /// string. Keep the general decoder for redefined codings and hooks.
    pub(crate) fn decoded_dired_text(
        &mut self, coding: Value, text: &str, names: Vec<std::ops::Range<usize>>,
    ) -> Out {
        if coding != self.intern("utf-8-unix") || self.coding_spec(coding)? == Value::NIL {
            return Ok(Value::NIL);
        }
        let system = self.string_coding(coding, Value::NIL)?;
        if system.eol != self.intern("unix")
            || self.vector_get(system.attrs, Value::expect_fixnum(3))? != self.intern("utf-8")
            || self.vector_get(system.attrs, Value::expect_fixnum(24))? != Value::NIL
            || self.coding_has_hooks(system.attrs)? {
            return Ok(Value::NIL);
        }
        let key = crate::properties::Key::of(self.intern("dired-filename")).expect("property symbol");
        let mut string = crate::data::LispString::new(text);
        let str_len = string.bytes().len();
        for (i, range) in names.into_iter().enumerate() {
            if i % 256 == 0 { self.native_poll()?; }
            string.properties.put_value(str_len, range, key, Value::TRUE, false, &mut self.vm.store_pool);
        }
        Ok(self.vm.allocate_object(crate::data::string_object(string)))
    }

    /// The converter owns its input across changes to the coding system.
    /// A large plain ASCII string may never enter the codec itself.
    fn coding_input(&mut self, string: Value) -> R<crate::lstring::OwnedStr> {
        let view = self.string_view_from(string, 0)?;
        if view.bytes.len() <= CHUNK { return Ok(crate::lstring::OwnedStr::copy(view)); }
        let len = view.bytes.len();
        let mut source = crate::lstring::OwnedStr {
            bytes: Vec::with_capacity(len), chars: view.len(), multibyte: view.is_multibyte(),
        };
        for start in (0..len).step_by(CHUNK) {
            if start != 0 { self.native_poll()?; }
            let bytes = self.string_view_from(string, 0)?.bytes;
            source.bytes.extend_from_slice(&bytes[start..len.min(start + CHUNK)]);
        }
        Ok(source)
    }

    pub(crate) fn coding_encode_region(&mut self, text: Value, coding: Value, from: i64, to: i64) -> Out {
        self.coding_convert_input(text, coding, Value::TRUE, Value::NIL, Some(EncodeFrom::Region { from, to }))
    }

    pub(crate) fn coding_convert_string(&mut self, string: Value, coding: Value, nocopy: Value, buffer: Value, encode: bool) -> Out {
        self.coding_convert_input(string, coding, nocopy, buffer, encode.then_some(EncodeFrom::String(string)))
    }

    fn coding_convert_input(
        &mut self, string: Value, coding: Value, nocopy: Value, buffer: Value, encoding: Option<EncodeFrom>,
    ) -> Out {
        let encode = encoding.is_some();
        let source = self.coding_input(string)?;
        self.check_symbol(coding)?;
        let last = self.intern("last-coding-system-used");
        let mut name = coding;
        if name == Value::NIL {
            name = self.intern("no-conversion");
            self.store_variable(last, name)?;
            if buffer == Value::NIL {
                return if nocopy == Value::NIL { self.propertized_copy(string, &[]) } else { Ok(string) };
            }
        }
        let system = self.string_coding(name, buffer)?;
        if self.coding_ascii_copy(system, source.bytes(), encode)? && (buffer == Value::NIL || buffer == Value::TRUE) {
            self.store_variable(last, name)?;
            if nocopy != Value::NIL { return Ok(string); }
            if encode { return Ok(self.make_string(source.bytes, false)); }
            let chars = source.bytes.len();
            return Ok(self.make_multibyte_string(source.bytes, chars, true));
        }
        let result = self.coding_converted_inner(system, source.view(), buffer, encoding, None, Origin::General)?;
        self.store_variable_named("last-coding-system-used", result.coding)?;
        Ok(result.text)
    }

    /// File reads need the detector's NUL and EOL decision even for ASCII.
    /// Return the coding alongside the text so insertion can publish it later.
    pub(in crate::prim) fn coding_decode_file(&mut self, string: Value, coding: Value) -> R<(Value, Value)> {
        let source = self.coding_input(string)?;
        let system = self.string_coding(coding, Value::NIL)?;
        let kind = self.vector_get(system.attrs, Value::expect_fixnum(3))?;
        let bom = self.vector_get(system.attrs, Value::expect_fixnum(24))?;
        if kind != self.intern("undecided") && self.pair(bom).is_none()
            && self.coding_ascii_copy(system, source.bytes(), false)? {
            let name = if self.kind(system.eol) == Kind::Vector
                && let Some(index) = self.coding_ascii_eol(source.bytes(), system.attrs)? {
                self.vector_get(system.eol, Value::expect_fixnum(index))?
            } else { coding };
            return Ok((string, name));
        }
        let result = self.coding_converted_inner(system, source.view(), Value::NIL, None, None, Origin::File)?;
        Ok((result.text, result.coding))
    }

    pub(super) fn coding_converted_stream(
        &mut self, system: StringCoding, source: StrView<'_>, stream: coding_safe::StreamPass,
    ) -> R<(Value, coding_safe::StreamPass)> {
        let result = self.coding_converted_inner(system, source, Value::NIL, None, Some(stream), Origin::General)?;
        self.store_variable_named("last-coding-system-used", result.coding)?;
        Ok((result.text, result.stream.unwrap_or(stream)))
    }

    fn coding_converted_inner(
        &mut self,
        mut system: StringCoding,
        source: StrView<'_>,
        buffer: Value,
        encoding: Option<EncodeFrom>,
        stream: Option<coding_safe::StreamPass>,
        origin: Origin,
    ) -> R<Converted> {
        let stop = if source.bytes.len() > CHUNK { self.native_stop() } else { crate::quit::NativeStop::never() };
        let mut pass = Pass { origin, stream, ..Pass::new(stop) };
        loop {
            let conversion = self.coding_convert(system, source, encoding, &mut pass).map_err(|fault| {
                if origin == Origin::File && matches!(&fault, Fault::Error(message) if message.starts_with(UNSUPPORTED_CODING))
                    && let Ok(name) = self.symbol_name(system.name) {
                    return Fault::unsupported(format_args!("insert-file-contents decoding with {name}"));
                }
                fault
            })?;
            match conversion {
                Conversion::Detected(found) => { system = self.string_coding(found, buffer)?; pass.stream = stream; }
                Conversion::Stopped => {
                    self.native_poll()?;
                    pass = Pass { origin, stream, ..Pass::new(crate::quit::NativeStop::never()) };
                }
                Conversion::Complete { coding, bytes, multibyte, runs, measured } => {
                    let text = self.coding_result_string(bytes, multibyte, runs, measured)?;
                    return Ok(Converted { text, coding, stream: pass.stream });
                }
            }
        }
    }

    pub(super) fn string_coding(&mut self, name: Value, buffer: Value) -> R<StringCoding> {
        let spec = self.coding_required(name)?;
        if buffer != Value::NIL && buffer != Value::TRUE {
            if !matches!(self.kind(buffer), Kind::Buffer | Kind::ByteBuffer) { return Err(Fault::Wrong("bufferp", buffer)); }
            if self.buffer_state(buffer).is_none_or(|state| !state.live) { return Err(Fault::Error("Selecting deleted buffer".into())); }
        }
        let attrs = self.vector_get(spec, Value::expect_fixnum(0))?;
        let eol = self.vector_get(spec, Value::expect_fixnum(2))?;
        let inhibit = self.intern("inhibit-eol-conversion");
        let inhibit_eol = self.variable_value(inhibit)?.unwrap_or(Value::NIL) != Value::NIL;
        Ok(StringCoding { name, spec, attrs, eol, inhibit_eol })
    }

    pub(super) fn coding_ascii_copy(&mut self, system: StringCoding, bytes: &[u8], encode: bool) -> R<bool> {
        if self.vector_get(system.attrs, Value::expect_fixnum(5))? == Value::NIL { return Ok(false); }
        let check_eol = !system.inhibit_eol && system.eol != self.intern("unix");
        let eol = if encode { b'\n' } else { b'\r' };
        for (i, part) in bytes.chunks(CHUNK).enumerate() {
            if i != 0 { self.native_poll()?; }
            if !part.is_ascii() || (check_eol && part.contains(&eol)) { return Ok(false); }
        }
        Ok(true)
    }

    pub(super) fn coding_codec(&mut self, kind: Value) -> R<Codec> {
        for (name, codec) in [("utf-8", Codec::Utf8), ("raw-text", Codec::Raw), ("undecided", Codec::Raw),
                              ("utf-16", Codec::Utf16), ("charset", Codec::Charset), ("iso-2022", Codec::Iso2022),
                              ("emacs-mule", Codec::Mule), ("shift-jis", Codec::ShiftJis), ("big5", Codec::Big5)] {
            if kind == self.intern(name) { return Ok(codec); }
        }
        let type_name = self.symbol_name(kind)?;
        Err(Fault::Error(format!("{UNSUPPORTED_CODING}{type_name} coding type is not implemented")))
    }

    fn coding_has_hooks(&self, attrs: Value) -> R<bool> {
        for index in [6, 7, 9, 10] {
            if self.vector_get(attrs, Value::expect_fixnum(index))? != Value::NIL { return Ok(true); }
        }
        Ok(false)
    }

    pub(super) fn coding_plain_required(&self, attrs: Value) -> R<()> {
        if self.coding_has_hooks(attrs)? {
            return Err(Fault::Error("string coding translation tables and conversion hooks are not implemented".into()));
        }
        Ok(())
    }

    fn coding_eol_mode(&mut self, system: StringCoding) -> usize {
        if system.inhibit_eol { 0 } else if system.eol == self.intern("dos") { 1 }
        else if system.eol == self.intern("mac") { 2 } else { 0 }
    }

    pub(super) fn coding_convert(&mut self, system: StringCoding,
        source: StrView<'_>, encoding: Option<EncodeFrom>, pass: &mut Pass,
    ) -> ConversionResult {
        let encode = encoding.is_some();
        let kind = self.vector_get(system.attrs, Value::expect_fixnum(3))?;
        let utf8 = kind == self.intern("utf-8");
        // Valid UTF-8 without CR already has the buffer's representation.
        if !encode && !source.is_multibyte() && utf8
            && let Some(result) = self.decode_utf8_fast(system, source.bytes, pass)?
        {
            return Ok(result);
        }
        if encode && source.is_multibyte() && (utf8 || kind == self.intern("raw-text") || kind == self.intern("undecided")) {
            self.coding_plain_required(system.attrs)?;
            let mut bytes = Vec::with_capacity(source.bytes.len() + 3);
            if utf8 && self.vector_get(system.attrs, Value::expect_fixnum(24))? != Value::NIL { bytes.extend_from_slice(&[239, 187, 191]); }
            let mode = [EolMode::Unix, EolMode::Dos, EolMode::Mac][self.coding_eol_mode(system)];
            encode_internal_plain(source.bytes, mode, &mut bytes, pass);
            return Ok(if pass.stopped { Conversion::Stopped } else { Conversion::plain(system.name, bytes, false) });
        }
        let bom = self.vector_get(system.attrs, Value::expect_fixnum(24))?;
        let category = self.category_index(system.attrs, 14)?;
        let wants_detect = !encode && (kind == self.intern("undecided")
            || (self.pair(bom).is_some() && matches!(category, CATEGORY_UTF_8_AUTO | CATEGORY_UTF_16_AUTO)));
        if wants_detect && !source.is_multibyte() {
            let found = self.coding_detected_system_pass(system.spec, system.attrs, source.bytes, pass)?;
            if pass.stopped { return Ok(Conversion::Stopped); }
            if let Some(found) = found { return Ok(Conversion::Detected(found)); }
        }
        if !encode && !source.is_multibyte() && (kind == self.intern("raw-text") || kind == self.intern("undecided")) {
            self.coding_plain_required(system.attrs)?;
            return self.decode_raw_fast(system, source.bytes, pass);
        }
        if let Some(result) = self.coding_try_direct_fast(system, kind, source, encode, pass)? {
            return Ok(result);
        }
        let tokens = if encode && utf8 && !source.is_multibyte() {
            coding_encode_unibyte(source.bytes, pass)
        } else { coding_source_tokens(source, pass) };
        if pass.stopped { return Ok(Conversion::Stopped); }
        if wants_detect && source.is_multibyte() {
            let found = self.coding_detected_system_pass(system.spec, system.attrs, &coding_detection_bytes(&tokens), pass)?;
            if pass.stopped { return Ok(Conversion::Stopped); }
            if let Some(found) = found { return Ok(Conversion::Detected(found)); }
        }
        let codec = self.coding_codec(kind)?;
        self.coding_plain_required(system.attrs)?;
        if let Some(from) = encoding { self.coding_encode_tokens(system, codec, bom, tokens, from, pass) }
        else { self.coding_decode_tokens(system, codec, bom, tokens, pass) }
    }

    fn decode_utf8_fast(&mut self, system: StringCoding, bytes: &[u8], pass: &mut Pass) -> R<Option<Conversion>> {
        if self.vector_get(system.attrs, Value::expect_fixnum(24))? != Value::NIL || self.coding_has_hooks(system.attrs)? {
            return Ok(None);
        }
        let check_lf = !system.inhibit_eol && self.kind(system.eol) == Kind::Vector;
        let Some((bytes, chars, has_lf)) = decode_utf8_plain_fast(bytes, check_lf, pass) else {
            return Ok(pass.stopped.then_some(Conversion::Stopped));
        };
        let precise = if has_lf { self.vector_get(system.eol, Value::expect_fixnum(0))? } else { system.name };
        Ok(Some(Conversion::Complete {
            coding: precise, bytes, multibyte: true, runs: Vec::new(), measured: Some((chars, true)),
        }))
    }

    fn decode_raw_fast(&mut self, system: StringCoding, source: &[u8], pass: &mut Pass) -> ConversionResult {
        let detected = if !system.inhibit_eol && self.kind(system.eol) == Kind::Vector {
            coding_eol_bytes(source, pass)
        } else {
            None
        };
        if pass.stopped { return Ok(Conversion::Stopped); }
        let mode = detected.unwrap_or_else(|| self.coding_eol_mode(system));
        let precise = if let Some(m) = detected { self.vector_get(system.eol, Value::expect_fixnum(m))? } else { system.name };
        let for_unibyte = self.vector_get(system.attrs, Value::expect_fixnum(12))? != Value::NIL;
        let bytes = decode_raw_bytes(source, mode, for_unibyte, pass);
        if pass.stopped { return Ok(Conversion::Stopped); }
        Ok(Conversion::plain(precise, bytes, !for_unibyte))
    }

    fn coding_try_direct_fast(
        &mut self,
        system: StringCoding,
        kind: Value,
        source: StrView<'_>,
        encode: bool,
        pass: &mut Pass,
    ) -> R<Option<Conversion>> {
        if !encode && !source.is_multibyte()
            && let Some(codec) = self.coding_direct_decode_codec(kind)
        {
            self.coding_plain_required(system.attrs)?;
            return self.decode_direct_fast(system, codec, source.bytes, pass);
        }
        if encode && source.is_multibyte() && kind == self.intern("charset") {
            self.coding_plain_required(system.attrs)?;
            let mode = self.coding_eol_mode(system);
            let mut bytes = Vec::new();
            self.encode_charset_multibyte_fast(system.attrs, source.bytes, mode, &mut bytes, pass)?;
            return Ok(Some(if pass.stopped { Conversion::Stopped } else { Conversion::plain(system.name, bytes, false) }));
        }
        Ok(None)
    }

    fn coding_direct_decode_codec(&mut self, kind: Value) -> Option<Codec> {
        if kind == self.intern("charset") { Some(Codec::Charset) }
        else if kind == self.intern("shift-jis") { Some(Codec::ShiftJis) }
        else if kind == self.intern("big5") { Some(Codec::Big5) }
        else { None }
    }

    fn decode_direct_fast(
        &mut self,
        system: StringCoding,
        codec: Codec,
        source: &[u8],
        pass: &mut Pass,
    ) -> R<Option<Conversion>> {
        if self.vector_get(system.attrs, Value::expect_fixnum(12))? != Value::NIL {
            return Ok(None);
        }
        let detected = if !system.inhibit_eol && self.kind(system.eol) == Kind::Vector {
            coding_eol_bytes(source, pass)
        } else {
            None
        };
        if pass.stopped { return Ok(Some(Conversion::Stopped)); }
        let mode = detected.unwrap_or_else(|| self.coding_eol_mode(system));
        if mode != 0 && memchr::memchr(b'\r', source).is_some() {
            return Ok(None);
        }
        let precise = if let Some(m) = detected {
            self.vector_get(system.eol, Value::expect_fixnum(m))?
        } else {
            system.name
        };
        let (bytes, runs, chars, utf8) = match codec {
            Codec::Charset => self.decode_charset_bytes_fast(system.attrs, source, pass)?,
            Codec::ShiftJis | Codec::Big5 => self.decode_double_bytes_fast(system.attrs, source, codec == Codec::ShiftJis, pass)?,
            _ => return Ok(None),
        };
        if pass.stopped { return Ok(Some(Conversion::Stopped)); }
        Ok(Some(Conversion::Complete { coding: precise, bytes, multibyte: true, runs, measured: Some((chars, utf8)) }))
    }

    fn coding_encode_tokens(&mut self, system: StringCoding,
        codec: Codec, bom: Value, tokens: Vec<CodingToken>, from: EncodeFrom, pass: &mut Pass,
    ) -> ConversionResult {
        let attrs = system.attrs;
        let mode = self.coding_eol_mode(system);
        // UTF-16 handles line ends while emitting units in its byte order.
        let tokens = if codec == Codec::Utf16 { tokens } else { coding_encode_eol(tokens, mode, pass) };
        if pass.stopped { return Ok(Conversion::Stopped); }
        let mut bytes = Vec::new();
        match codec {
            Codec::Utf16 => self.coding_encode_utf16(attrs, bom, &tokens, mode, &mut bytes, pass)?,
            Codec::Charset => self.coding_encode_charset(attrs, &tokens, &mut bytes, pass)?,
            Codec::Iso2022 => bytes = self.coding_encode_iso_2022(attrs, &tokens, from, mode, pass)?,
            Codec::Mule => bytes = self.coding_encode_emacs_mule(attrs, &tokens, pass)?,
            Codec::ShiftJis | Codec::Big5 => bytes = self.coding_encode_double(attrs, &tokens, codec == Codec::ShiftJis, pass)?,
            Codec::Utf8 | Codec::Raw => {
                if codec == Codec::Utf8 && bom != Value::NIL { bytes.extend_from_slice(&[239, 187, 191]); }
                for chunk in tokens.chunks(CHUNK) {
                    emit_tokens(chunk, &mut bytes);
                    if !pass.check() { return Ok(Conversion::Stopped); }
                }
            }
        }
        Ok(if pass.stopped { Conversion::Stopped } else { Conversion::plain(system.name, bytes, false) })
    }

    fn coding_decode_tokens(&mut self, system: StringCoding,
        codec: Codec, bom: Value, tokens: Vec<CodingToken>, pass: &mut Pass,
    ) -> ConversionResult {
        let attrs = system.attrs;
        // UTF-16 line ends are characters, found and converted after decoding.
        let tokens = if codec == Codec::Utf16 { self.coding_decode_utf16(attrs, bom, &tokens, pass)? } else { tokens };
        let detected = if !system.inhibit_eol && self.kind(system.eol) == Kind::Vector {
            coding_eol(tokens.iter().copied(), pass)
        } else { None };
        if pass.stopped { return Ok(Conversion::Stopped); }
        let mode = detected.unwrap_or_else(|| self.coding_eol_mode(system));
        let precise = if let Some(mode) = detected { self.vector_get(system.eol, Value::expect_fixnum(mode))? } else { system.name };
        let tokens = if codec == Codec::Utf8 {
            coding_utf8_tokens(&tokens, bom != Value::NIL, !system.inhibit_eol && system.eol == self.intern("dos"), pass)
        } else { tokens };
        let tokens = if mode == 0 { tokens } else { coding_decode_eol(tokens, mode, pass) };
        if pass.stopped { return Ok(Conversion::Stopped); }
        let (tokens, runs) = match codec {
            Codec::Charset => self.coding_decode_charset(attrs, &tokens, pass)?,
            Codec::Iso2022 => self.coding_decode_iso_2022(attrs, &tokens, pass)?,
            Codec::Mule => self.coding_decode_emacs_mule(&tokens, pass)?,
            Codec::ShiftJis | Codec::Big5 => self.coding_decode_double(attrs, &tokens, codec == Codec::ShiftJis, pass)?,
            _ => (tokens, Vec::new()),
        };
        if pass.stopped { return Ok(Conversion::Stopped); }
        let for_unibyte = codec != Codec::Utf8 && self.vector_get(attrs, Value::expect_fixnum(12))? != Value::NIL;
        let (bytes, runs) = if runs.is_empty() {
            (coding_decoded_bytes(&tokens, for_unibyte, pass), runs)
        } else {
            coding_decoded_bytes_with_runs(&tokens, for_unibyte, &runs, pass)?
        };
        if pass.stopped { return Ok(Conversion::Stopped); }
        Ok(Conversion::Complete { coding: precise, bytes, multibyte: !for_unibyte, runs, measured: None })
    }

    fn coding_result_string(
        &mut self,
        bytes: Vec<u8>,
        multibyte: bool,
        runs: Vec<CharsetRun>,
        measured: Option<(usize, bool)>,
    ) -> Out {
        let make = |leaf: &mut Self, bytes: Vec<u8>| match measured {
            Some((chars, utf8)) if multibyte => leaf.make_multibyte_string(bytes, chars, utf8),
            _ => leaf.make_string(bytes, multibyte),
        };
        if !runs.iter().any(|&(from, to, _)| from < to) {
            return Ok(make(self, bytes));
        }
        // produce_charset: bulk-build the `charset` property runs in one O(R) pass.
        let key_sym = self.intern("charset");
        let Some(prop_key) = crate::properties::Key::of(key_sym) else {
            return Ok(make(self, bytes));
        };
        let key = crate::store_val::store_key(prop_key);
        let total = bytes.len();
        let built = self.build_charset_prop_runs(key, total, runs)?;
        let mut string = match measured {
            Some((chars, utf8)) if multibyte => crate::data::LispString::from_multibyte(bytes, chars, utf8),
            _ => crate::data::LispString::from_bytes(bytes, multibyte),
        };
        string.properties = crate::data::StringProperties::from_runs(built, false);
        let object = self.vm.string_object(string);
        Ok(self.vm.allocate_object(object))
    }

    fn build_charset_prop_runs(
        &mut self,
        key: romacs_store::Key,
        total: usize,
        runs: Vec<CharsetRun>,
    ) -> R<romacs_store::Runs<romacs_store::PropSet<crate::store_val::StoreVal>>> {
        let mut sets: HashMap<usize, romacs_store::PropSet<crate::store_val::StoreVal>> = HashMap::default();
        let mut prop_runs: Vec<(usize, romacs_store::PropSet<crate::store_val::StoreVal>)> = Vec::new();
        prop_runs.try_reserve(runs.len().saturating_mul(2).saturating_add(1))
            .map_err(|_| Fault::Error("memory exhausted".into()))?;
        let mut cursor = 0usize;
        for (idx, (from, to, id)) in runs.into_iter().enumerate() {
            if idx != 0 && idx.is_multiple_of(4096) {
                self.native_poll()?;
            }
            if from >= to { continue; }
            if from > cursor {
                prop_runs.push((from - cursor, romacs_store::PropSet::default()));
            }
            let set = if let Some(cached) = sets.get(&id) {
                cached.clone()
            } else {
                let name = self.charset_id_name(id);
                let sv = self.vm.intern_store_val(name);
                let built = romacs_store::PropSet::from_pairs(&[(key, sv, romacs_store::Typed::None)]);
                sets.insert(id, built.clone());
                built
            };
            prop_runs.push((to - from, set));
            cursor = to;
        }
        if cursor < total {
            prop_runs.push((total - cursor, romacs_store::PropSet::default()));
        }
        if prop_runs.len() <= 4096 {
            return Ok(romacs_store::Runs::from_runs(prop_runs));
        }
        let mut iter = prop_runs.into_iter();
        let mut acc = romacs_store::Runs::from_runs(iter.by_ref().take(4096));
        loop {
            self.native_poll()?;
            let chunk = romacs_store::Runs::from_runs(iter.by_ref().take(4096));
            if chunk.is_empty() {
                break;
            }
            acc.join(chunk);
        }
        Ok(acc)
    }

    /// Keep lone surrogates as code units. An odd high byte is a raw
    /// character that strict writes refuse. Refuse an odd ASCII byte here
    /// before it becomes indistinguishable from a complete ASCII unit.
    fn coding_decode_utf16(&mut self, attrs: Value, bom: Value, tokens: &[CodingToken], pass: &mut Pass) -> R<Vec<CodingToken>> {
        let big = self.vector_get(attrs, Value::expect_fixnum(25))? == self.intern("big");
        coding_safe::decode_utf16_tokens(tokens, big, bom == Value::TRUE, pass)
            .map_err(|byte| Fault::Error(format!(
                "Incomplete UTF-16 code unit at end of input (#x{byte:02X}). \
                 Use find-file-literally or no-conversion to visit the raw bytes."
            )))
    }

    /// coding.c `encode_coding_utf_16`: a BOM unless the system has none,
    /// then each character as one unit or a surrogate pair; raw bytes and
    /// other non-Unicode characters become the default character. Line ends
    /// convert as characters.
    fn coding_encode_utf16(&mut self, attrs: Value, bom: Value, tokens: &[CodingToken], mode: usize, bytes: &mut Vec<u8>, pass: &mut Pass) -> R<()> {
        let big = self.vector_get(attrs, Value::expect_fixnum(25))? == self.intern("big");
        let default = self.coding_replacement(attrs)?;
        coding_safe::encode_utf16_tokens(tokens, (big, default, bom != Value::NIL), mode, bytes, pass)
    }

    /// Select a system for undecided input or a Unicode BOM pair, and
    /// return the EOL subsidiary index from the initial scan.
    pub(crate) fn coding_detect(&mut self, bytes: &[u8], attrs: Value) -> R<(Option<Value>, Option<usize>)> {
        let mut pass = Pass::new(crate::quit::NativeStop::never());
        self.coding_detect_pass(bytes, attrs, &mut pass)
    }
}

/// `encode_coding_utf_8` and `encode_coding_raw_text` over INTERNAL, text in
/// GNU's internal form, appended to OUT: a raw-byte character (its lead C0
/// or C1) is its byte, any other character its own bytes, and a line end
/// is what MODE makes it, as `consume_chars` converts it.
/// PASS is asked between windows of about [`CHUNK`] bytes, each ending
/// past a raw byte's lead (C0 or C1, never a UTF-8 lead) and its follower.
fn encode_internal_plain(internal: &[u8], mode: EolMode, out: &mut Vec<u8>, pass: &mut Pass) {
    let mut rest = internal;
    while !rest.is_empty() {
        let mut end = rest.len().min(CHUNK);
        if end < rest.len() && matches!(rest[end - 1], 0xc0 | 0xc1) { end += 1; }
        encode_internal_slice(&rest[..end], mode, out);
        rest = &rest[end..];
        if !rest.is_empty() && !pass.check() { return; }
    }
}

fn coding_emit(code: u32, bytes: &mut Vec<u8>) {
    let mut encoded = [0; 5];
    let width = crate::lstring::char_string(code, &mut encoded);
    bytes.extend_from_slice(&encoded[..width]);
}

/// Emit decoded TOKENS into internal bytes while translating char-indexed
/// charset RUNS into byte-indexed runs in one O(N) pass.
fn coding_decoded_bytes_with_runs(
    tokens: &[CodingToken],
    for_unibyte: bool,
    runs: &[CharsetRun],
    pass: &mut Pass,
) -> R<(Vec<u8>, Vec<CharsetRun>)> {
    let mut bytes = Vec::new();
    bytes.try_reserve(tokens.len()).map_err(|_| Fault::Error("memory exhausted".into()))?;
    let mut byte_runs = Vec::new();
    byte_runs.try_reserve(runs.len()).map_err(|_| Fault::Error("memory exhausted".into()))?;
    let mut run_idx = 0usize;
    while run_idx < runs.len() && runs[run_idx].0 >= runs[run_idx].1 {
        run_idx += 1;
    }
    let mut active: Option<(usize, usize, usize)> = None;
    for (chunk_idx, chunk) in tokens.chunks(CHUNK).enumerate() {
        let base = chunk_idx * CHUNK;
        for (offset, &token) in chunk.iter().enumerate() {
            let char_idx = base + offset;
            if active.is_none() && run_idx < runs.len() && char_idx == runs[run_idx].0 {
                let (_, end, id) = runs[run_idx];
                active = Some((bytes.len(), end, id));
            }
            if for_unibyte {
                bytes.push(match token {
                    CodingToken::Byte(byte) => byte,
                    CodingToken::Character(code) => code.to_le_bytes()[0].wrapping_neg(),
                });
            } else {
                coding_emit(token.character(), &mut bytes);
            }
            if let Some((byte_start, char_end, id)) = active && char_idx + 1 == char_end {
                byte_runs.push((byte_start, bytes.len(), id));
                active = None;
                run_idx += 1;
                while run_idx < runs.len() && runs[run_idx].0 >= runs[run_idx].1 {
                    run_idx += 1;
                }
            }
        }
        if !pass.check() { return Ok((bytes, byte_runs)); }
    }
    Ok((bytes, byte_runs))
}

fn emit_tokens(tokens: &[CodingToken], bytes: &mut Vec<u8>) {
    for &token in tokens {
        match token {
            CodingToken::Byte(byte) => bytes.push(byte),
            CodingToken::Character(code) => coding_emit(code, bytes),
        }
    }
}

/// The bytes detection reads: raw bytes as themselves; a character as its
/// internal representation (ledger/divergences VM2-CODING-DETECT-MULTIBYTE).
fn coding_detection_bytes(tokens: &[CodingToken]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(tokens.len());
    emit_tokens(tokens, &mut bytes);
    bytes
}

/// Decoding BYTES with the `utf-8` coding system (no BOM, line ends
/// detected unless `INHIBIT_EOL`) as `coding_convert_string` does, without a
/// coding-system lookup: the internal bytes of the multibyte result.
pub(super) fn decode_utf8_detecting_eol(bytes: &[u8], inhibit_eol: bool) -> Vec<u8> {
    // Valid UTF-8 whose line ends stay as they are is its own internal form.
    if (inhibit_eol || !bytes.contains(&b'\r')) && std::str::from_utf8(bytes).is_ok() {
        return bytes.to_vec();
    }
    let tokens: Vec<CodingToken> = bytes.iter().map(|&b| CodingToken::Byte(b)).collect();
    let never = &mut Pass::new(crate::quit::NativeStop::never());
    let mode = if inhibit_eol { 0 } else { coding_eol(tokens.iter().copied(), never).unwrap_or(0) };
    let tokens = coding_utf8_tokens(&tokens, false, false, never);
    let tokens = coding_decode_eol(tokens, mode, never);
    coding_decoded_bytes(&tokens, false, never)
}
