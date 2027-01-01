//! Assemble format fields in their original encoding. For multibyte
//! results, promote raw octets and move property spans with them.
use super::properties::Placement;
use crate::prim::prims::concat::{JoinKind, append_byte8};
use crate::{Result, Value, Vm, lstring};
use std::ops::Range;

pub(super) struct Output {
    bytes: Vec<u8>,
    raw: Vec<Range<usize>>,
    kind: JoinKind,
    placement: Placement,
}

impl Output {
    pub(super) fn new(template: usize, styled: bool, multibyte: bool) -> Self {
        Self {
            bytes: Vec::new(),
            raw: Vec::new(),
            kind: JoinKind::ascii(multibyte),
            placement: Placement::new(template, styled),
        }
    }

    pub(super) fn note(&mut self, kind: JoinKind) {
        self.kind = self.kind.max(kind);
    }

    pub(super) fn land(&mut self, range: Range<usize>) {
        self.placement.land(range, self.bytes.len());
    }

    pub(super) fn literal(&mut self, code: u32, byte_template: bool) {
        if byte_template && let Ok(byte) = u8::try_from(code) {
            self.append(&[byte], true);
        } else {
            let mut encoded = [0; 5];
            let width = lstring::char_string(code, &mut encoded);
            self.append(&encoded[..width], false);
        }
    }

    /// Keep a leading printed field in its own storage. Copying an entire
    /// string again here would follow the printer's last quit check.
    pub(super) fn append_field(&mut self, bytes: Vec<u8>, kind: JoinKind) {
        if kind == JoinKind::Octets {
            self.octets(&bytes, false);
            return;
        }
        self.note(kind);
        // Precision may have truncated a very large field to a few bytes.
        if self.bytes.is_empty() && bytes.capacity() / 2 <= bytes.len() {
            self.bytes = bytes;
        } else {
            self.bytes.extend_from_slice(&bytes);
        }
    }

    pub(super) fn append(&mut self, bytes: &[u8], raw: bool) {
        let kind = if raw { JoinKind::of(bytes, false) } else { JoinKind::encoded(bytes) };
        if kind == JoinKind::Octets {
            self.octets(bytes, raw);
        } else {
            self.note(kind);
            self.bytes.extend_from_slice(bytes);
        }
    }

    /// Keep byte8 in the same ranges as raw fields until we know whether
    /// a later field requires promotion.
    fn octets(&mut self, bytes: &[u8], raw: bool) {
        self.kind = self.kind.max(JoinKind::Octets);
        let start = self.bytes.len();
        if raw {
            self.bytes.extend_from_slice(bytes);
        } else {
            append_byte8(&mut self.bytes, bytes);
        }
        if let Some(last) = self.raw.last_mut() && last.end == start {
            last.end = self.bytes.len();
        } else {
            self.raw.push(start..self.bytes.len());
        }
    }

    pub(super) fn text(&mut self, bytes: &[u8], raw: bool, leading: usize, styled: Option<Value>, formatted: bool) {
        let start = self.bytes.len();
        self.append(bytes, raw);
        if let Some(value) = styled {
            self.placement.field(start..self.bytes.len(), leading, value, formatted);
        }
    }

    #[inline]
    pub(super) fn needs_promote(&self) -> bool {
        self.kind == JoinKind::Text && !self.raw.is_empty()
    }

    #[inline]
    pub(super) fn into_parts(self) -> (Vec<u8>, bool, Placement) {
        (self.bytes, self.kind.multibyte(), self.placement)
    }

    #[cold]
    pub(super) fn finish_promoted(mut self, vm: &mut Vm) -> Result<(Vec<u8>, bool, Placement)> {
        let bytes = promote(&self.bytes, &self.raw, &mut self.placement, vm)?;
        Ok((bytes, true, self.placement))
    }
}

/// A high byte from a unibyte source is one raw-byte character, even
/// when its neighbours look like UTF-8. Never decode the mixed stream.
fn promote(bytes: &[u8], raw: &[Range<usize>], placement: &mut Placement, vm: &mut Vm) -> Result<Vec<u8>> {
    let mut shift = placement.shifter();
    let mut out = Vec::with_capacity(bytes.len());
    let mut copied = 0;
    let mut scanned = 0usize;
    for range in raw {
        for (index, &byte) in bytes[range.clone()].iter().enumerate() {
            scanned += 1;
            if scanned >= crate::quit::KERNEL_CHUNK {
                scanned = 0;
                vm.native_poll_text()?;
            }
            if byte.is_ascii() { continue; }
            let at = range.start + index;
            out.extend_from_slice(&bytes[copied..at]);
            shift(at, out.len() - at);
            let mut encoded = [0; 5];
            let width = lstring::char_string(lstring::BYTE8_OFFSET + u32::from(byte), &mut encoded);
            out.extend_from_slice(&encoded[..width]);
            copied = at + 1;
        }
    }
    out.extend_from_slice(&bytes[copied..]);
    shift(bytes.len(), out.len() - bytes.len());
    Ok(out)
}
