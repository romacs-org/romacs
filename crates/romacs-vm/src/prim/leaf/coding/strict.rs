//! Encoding for a file, which keeps the text it is given or is not written.
use super::{CHUNK, Conversion, Fault, Leaf, Pass, R, StringCoding, Value};
use crate::lstring::{BYTE8_OFFSET, MAX_5_BYTE_CHAR, OwnedStr};
use crate::prim::Out;
use crate::quit::NativeStop;

/// What an encoder does with a character its coding system cannot write.
pub(super) enum Unencodable {
    /// Write the system's default character, as `encode-coding-string` does.
    Substitute,
    /// Fail. The text is for a file, in the coding system named here.
    Refuse(String),
}

impl Pass {
    /// Every encoder asks this before it writes anything else in place of C.
    pub(in crate::prim::leaf) fn may_substitute(&self, c: u32) -> R<()> {
        match &self.unencodable {
            Unencodable::Substitute => Ok(()),
            Unencodable::Refuse(coding) => Err(Fault::Error(refusal(c, coding))),
        }
    }
}

fn refusal(c: u32, coding: &str) -> String {
    let what = match char::from_u32(c) {
        Some(ch) if ch.is_control() => format!("U+{c:04X}"),
        Some(ch) => format!("‘{ch}’ (U+{c:04X})"),
        None if c > MAX_5_BYTE_CHAR => format!("the raw byte #x{:02X}", c - BYTE8_OFFSET),
        None => format!("the character #x{c:X}"),
    };
    format!("Coding system {coding} cannot encode {what}, so nothing was written. \
             Choose another, such as utf-8, with ‘set-buffer-file-coding-system’")
}

impl Leaf<'_> {
    /// SOURCE as SYSTEM writes it, or the error `refusal` words.
    pub(in crate::prim::leaf) fn encode_for_file(&mut self, system: StringCoding, source: OwnedStr) -> R<Vec<u8>> {
        if self.coding_ascii_copy(system, source.bytes(), true)? { return Ok(source.bytes); }
        let stop = if source.bytes.len() > CHUNK { self.native_stop() } else { NativeStop::never() };
        let mut pass = Pass::new(stop);
        pass.unencodable = Unencodable::Refuse(self.symbol_name(system.name)?);
        loop {
            match self.coding_convert(system, source.view(), true, &mut pass)? {
                Conversion::Stopped => {
                    self.native_poll()?;
                    pass = Pass { unencodable: pass.unencodable, ..Pass::new(NativeStop::never()) };
                }
                Conversion::Complete { bytes, .. } => return Ok(bytes),
                Conversion::Detected(_) => return Err(Fault::Error("Encoding detected a coding system".into())),
            }
        }
    }

    pub(crate) fn encode_string_for_file(&mut self, string: Value, coding: Value) -> Out {
        let source = self.coding_input(string)?;
        let system = self.string_coding(coding, Value::NIL)?;
        let bytes = self.encode_for_file(system, source)?;
        Ok(self.make_string(bytes, false))
    }
}
