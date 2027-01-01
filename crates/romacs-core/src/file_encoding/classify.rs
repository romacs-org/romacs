//! Decide whether a visited file is text or bytes. A file is text only when
//! every byte of it is valid in one Unicode encoding.
use super::Utf8StreamScan;
use std::ops::ControlFlow;

/// The encoding a byte order mark names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Signature {
    Utf8,
    Utf16Le,
    Utf16Be,
}

impl Signature {
    /// The mark HEAD, a file's first three bytes or more, starts with.
    #[must_use]
    pub fn of(head: &[u8]) -> Option<Self> {
        match head {
            [0xEF, 0xBB, 0xBF, ..] => Some(Self::Utf8),
            [0xFF, 0xFE, ..] => Some(Self::Utf16Le),
            [0xFE, 0xFF, ..] => Some(Self::Utf16Be),
            _ => None,
        }
    }

    fn len(self) -> usize {
        if self == Self::Utf8 { 3 } else { 2 }
    }
}

/// Why a file is bytes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ByteReason {
    Nul,
    Malformed,
}

/// What a whole file holds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileText {
    Ascii,
    Utf8,
    Signed(Signature),
    Bytes(ByteReason),
}

/// A strict UTF-16 scan of the text after its mark. A unit or a surrogate
/// pair may be split between two chunks.
struct Utf16Scan {
    big_endian: bool,
    first: bool,
    half: Option<u8>,
    high: bool,
}

impl Utf16Scan {
    fn new(big_endian: bool) -> Self {
        Self { big_endian, first: true, half: None, high: false }
    }

    fn feed(&mut self, chunk: &[u8]) -> bool {
        for &byte in chunk {
            let Some(half) = self.half.take() else {
                self.half = Some(byte);
                continue;
            };
            let pair = [half, byte];
            let unit = if self.big_endian { u16::from_be_bytes(pair) } else { u16::from_le_bytes(pair) };
            if !self.unit(unit) {
                return false;
            }
        }
        true
    }

    fn unit(&mut self, unit: u16) -> bool {
        // FF FE 00 00 is the mark of UTF-32, which no coding system reads.
        if std::mem::take(&mut self.first) && !self.big_endian && unit == 0 {
            return false;
        }
        let high = (0xD800..0xDC00).contains(&unit);
        let low = (0xDC00..0xE000).contains(&unit);
        std::mem::replace(&mut self.high, high) == low
    }

    fn finish(&self) -> bool {
        self.half.is_none() && !self.high
    }
}

enum State {
    /// Fewer than three bytes seen: a mark may still be incomplete.
    Head { bytes: [u8; 3], len: usize },
    Plain { utf8: Utf8StreamScan, ascii: bool, malformed: bool },
    SignedUtf8(Utf8StreamScan),
    SignedUtf16(Signature, Utf16Scan),
    Bytes(ByteReason),
}

/// Classify a file from its chunks, split anywhere.
pub struct FileTextScan {
    nul_is_bytes: bool,
    state: State,
}

impl FileTextScan {
    /// With `nul_is_bytes` a NUL makes a file without a mark bytes, and is
    /// then the reason given even when the file is malformed too.
    #[must_use]
    pub fn new(nul_is_bytes: bool) -> Self {
        Self { nul_is_bytes, state: State::Head { bytes: [0; 3], len: 0 } }
    }

    /// Scan one chunk. `Break` means no later chunk can change the answer.
    pub fn feed(&mut self, chunk: &[u8]) -> ControlFlow<()> {
        let mut rest = chunk;
        if let State::Head { bytes, len } = &mut self.state {
            let take = (3 - *len).min(rest.len());
            bytes[*len..*len + take].copy_from_slice(&rest[..take]);
            *len += take;
            rest = &rest[take..];
            if *len < 3 {
                return ControlFlow::Continue(());
            }
            self.leave_head()?;
        }
        self.scan(rest)
    }

    /// What the chunks fed so far hold, as a whole file.
    #[must_use]
    pub fn finish(mut self) -> FileText {
        let _ = self.leave_head();
        match self.state {
            State::Bytes(reason) => FileText::Bytes(reason),
            State::Head { .. } | State::Plain { ascii: true, .. } => FileText::Ascii,
            State::Plain { utf8, malformed: false, .. } if utf8.finish() => FileText::Utf8,
            State::SignedUtf8(utf8) if utf8.finish() => FileText::Signed(Signature::Utf8),
            State::SignedUtf16(signature, utf16) if utf16.finish() => FileText::Signed(signature),
            State::Plain { .. } | State::SignedUtf8(_) | State::SignedUtf16(..) => {
                FileText::Bytes(ByteReason::Malformed)
            }
        }
    }

    /// Choose the scan the first bytes call for, and give it those after
    /// the mark.
    fn leave_head(&mut self) -> ControlFlow<()> {
        let State::Head { bytes, len } = self.state else { return ControlFlow::Continue(()) };
        let head = &bytes[..len];
        let signature = Signature::of(head);
        self.state = match signature {
            None => State::Plain { utf8: Utf8StreamScan::new(0), ascii: true, malformed: false },
            Some(Signature::Utf8) => {
                // The scan refuses a mark at its start. Past the file's own
                // mark U+FEFF is a character like any other.
                let mut utf8 = Utf8StreamScan::new(0);
                utf8.feed(b" ");
                State::SignedUtf8(utf8)
            }
            Some(signature) => State::SignedUtf16(signature, Utf16Scan::new(signature == Signature::Utf16Be)),
        };
        self.scan(&head[signature.map_or(0, Signature::len)..])
    }

    fn scan(&mut self, chunk: &[u8]) -> ControlFlow<()> {
        let reason = match &mut self.state {
            State::Head { .. } => None,
            State::Bytes(reason) => Some(*reason),
            State::Plain { utf8, ascii, malformed } => {
                *ascii &= chunk.is_ascii();
                *malformed = *malformed || !utf8.feed(chunk);
                if self.nul_is_bytes && memchr::memchr(0, chunk).is_some() {
                    Some(ByteReason::Nul)
                } else {
                    // A later NUL is the better reason, so look on for one.
                    (*malformed && !self.nul_is_bytes).then_some(ByteReason::Malformed)
                }
            }
            State::SignedUtf8(utf8) => (!utf8.feed(chunk)).then_some(ByteReason::Malformed),
            State::SignedUtf16(_, utf16) => (!utf16.feed(chunk)).then_some(ByteReason::Malformed),
        };
        let Some(reason) = reason else { return ControlFlow::Continue(()) };
        self.state = State::Bytes(reason);
        ControlFlow::Break(())
    }
}

#[cfg(test)]
mod tests {
    use super::{ByteReason, FileText, FileTextScan, Signature};

    const MALFORMED: FileText = FileText::Bytes(ByteReason::Malformed);
    const NUL: FileText = FileText::Bytes(ByteReason::Nul);

    fn classify(chunks: &[&[u8]], nul_is_bytes: bool) -> FileText {
        let mut scan = FileTextScan::new(nul_is_bytes);
        for chunk in chunks {
            if scan.feed(chunk).is_break() {
                break;
            }
        }
        scan.finish()
    }

    /// BYTES must be EXPECTED split at any two places, and byte by byte.
    fn check(bytes: &[u8], nul_is_bytes: bool, expected: FileText) {
        for first in 0..=bytes.len() {
            for second in first..=bytes.len() {
                let chunks = [&bytes[..first], &bytes[first..second], &bytes[second..]];
                let got = classify(&chunks, nul_is_bytes);
                assert_eq!(got, expected, "{bytes:02x?} split at {first} and {second}");
            }
        }
        let single: Vec<&[u8]> = bytes.chunks(1).collect();
        assert_eq!(classify(&single, nul_is_bytes), expected, "{bytes:02x?} byte by byte");
    }

    #[test]
    fn text_without_a_mark_is_strict_utf_8() {
        let cases: [(&[u8], FileText); 18] = [
            (b"", FileText::Ascii),
            (b"a", FileText::Ascii),
            (b"plain\r\n\x1b(B", FileText::Ascii),
            ("h\u{e9} \u{65e5} \u{1f600}".as_bytes(), FileText::Utf8),
            (b"a\xEF\xBB\xBFb", FileText::Utf8),
            (b"\xED\x9F\xBF\xEE\x80\x80\xF4\x8F\xBF\xBF", FileText::Utf8),
            (b"caf\xE9\n", MALFORMED),
            (b"ab\xC3", MALFORMED),
            (b"ab\xE6\x97", MALFORMED),
            (b"ab\xF0\x9F\x98", MALFORMED),
            (b"\xE6\x97a\n", MALFORMED),
            (b"\xC0\xAF.", MALFORMED),
            (b"\xE0\x80\xAF.", MALFORMED),
            (b"\xF0\x80\x80\xAF.", MALFORMED),
            (b"\xED\xA0\x80.", MALFORMED),
            (b"\xF4\x90\x80\x80.", MALFORMED),
            (b"\x80", MALFORMED),
            (b"\xEF\xBB", MALFORMED),
        ];
        for (bytes, expected) in cases {
            check(bytes, true, expected);
            check(bytes, false, expected);
        }
    }

    #[test]
    fn a_nul_makes_bytes_unless_inhibited() {
        let cases: [(&[u8], FileText); 5] = [
            (b"a\0b", FileText::Ascii),
            (b"\0", FileText::Ascii),
            (b"\xC3\xA9\0", FileText::Utf8),
            (b"\xE9a\0", MALFORMED),
            (b"\0\xE9", MALFORMED),
        ];
        for (bytes, inhibited) in cases {
            check(bytes, true, NUL);
            check(bytes, false, inhibited);
        }
    }

    #[test]
    fn a_marked_file_must_be_valid_throughout() {
        let (utf8, le, be) =
            (FileText::Signed(Signature::Utf8), FileText::Signed(Signature::Utf16Le), FileText::Signed(Signature::Utf16Be));
        let cases: [(&[u8], FileText); 21] = [
            (b"\xEF\xBB\xBF", utf8),
            (b"\xEF\xBB\xBFa\xC3\xA9", utf8),
            (b"\xEF\xBB\xBF\xEF\xBB\xBFa", utf8),
            (b"\xEF\xBB\xBFa\0b", utf8),
            (b"\xEF\xBB\xBFcaf\xE9", MALFORMED),
            (b"\xEF\xBB\xBF\xC3", MALFORMED),
            (b"\xFF\xFE", le),
            (b"\xFF\xFEa\0\n\0", le),
            (b"\xFF\xFEa\0\0\0", le),
            (b"\xFF\xFE\x3D\xD8\x00\xDE", le),
            (b"\xFF\xFEa\0b", MALFORMED),
            (b"\xFF\xFEa", MALFORMED),
            (b"\xFF\xFE\x3D\xD8", MALFORMED),
            (b"\xFF\xFE\x3D\xD8a\0", MALFORMED),
            (b"\xFF\xFE\x3D\xD8\x3D\xD8", MALFORMED),
            (b"\xFF\xFE\x00\xDEa\0", MALFORMED),
            (b"\xFF\xFE\0\0", MALFORMED),
            (b"\xFE\xFF", be),
            (b"\xFE\xFF\0a\xD8\x3D\xDE\x00", be),
            (b"\xFE\xFF\xDE\x00\0a", MALFORMED),
            (b"\xFE\xFF\0a\0", MALFORMED),
        ];
        for (bytes, expected) in cases {
            check(bytes, true, expected);
            check(bytes, false, expected);
        }
    }
}
