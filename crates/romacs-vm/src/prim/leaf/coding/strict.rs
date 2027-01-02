//! Encoding for a file, which keeps the text it is given or is not written.
use super::{CHUNK, Conversion, EncodeFrom, Fault, Leaf, Pass, R, StringCoding};
use crate::lstring::{BYTE8_OFFSET, MAX_5_BYTE_CHAR, OwnedStr};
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
             Choose another coding system, such as utf-8")
}

impl Leaf<'_> {
    /// SOURCE as SYSTEM writes it, or the error `refusal` words.
    pub(in crate::prim::leaf) fn encode_for_file(&mut self, system: StringCoding, source: OwnedStr, from: EncodeFrom) -> R<Vec<u8>> {
        if self.coding_ascii_copy(system, source.bytes(), true)? { return Ok(source.bytes); }
        let stop = if source.bytes.len() > CHUNK { self.native_stop() } else { NativeStop::never() };
        self.encode_or_refuse(system, &source, from, stop)
    }

    /// A pass that STOP ends, and no quit follows, runs again to its end.
    fn encode_or_refuse(&mut self, system: StringCoding, source: &OwnedStr, from: EncodeFrom, stop: NativeStop) -> R<Vec<u8>> {
        let mut pass = Pass::new(stop);
        pass.unencodable = Unencodable::Refuse(self.symbol_name(system.name)?);
        loop {
            match self.coding_convert(system, source.view(), Some(from), &mut pass)? {
                Conversion::Stopped => {
                    self.native_poll()?;
                    pass = Pass { unencodable: pass.unencodable, ..Pass::new(NativeStop::never()) };
                }
                Conversion::Complete { bytes, .. } => return Ok(bytes),
                Conversion::Detected(_) => return Err(Fault::Error("Encoding detected a coding system".into())),
            }
        }
    }
}

/// The character is past the first look at the quit probe, so only the second
/// pass meets it. With the substitutes that `Pass::new` allows, it would
/// go out as "?".
#[test]
fn a_pass_that_runs_again_still_refuses() -> crate::Result<()> {
    use super::Value;
    let mut vm = crate::Vm::new();
    vm.eval_source("(define-coding-system-internal 'strict-ascii ?A 'charset '(ascii) t nil nil nil nil ?? nil nil 'unix)")?;
    let signal = std::sync::Arc::new(crate::quit::QuitSignal::new());
    signal.set_busy(true);
    assert!(signal.interrupt(), "a busy evaluator takes the press");
    let stop = NativeStop::with_test_signal(signal);
    let text = "a".repeat(2 * CHUNK) + "α";
    let source = OwnedStr { chars: 2 * CHUNK + 1, bytes: text.into_bytes(), multibyte: true };
    let mut cx = Leaf::new(&mut vm);
    let from = EncodeFrom::String(cx.make_string(source.bytes.clone(), true));
    let name = cx.intern("strict-ascii");
    let Ok(system) = cx.string_coding(name, Value::NIL) else { panic!("strict-ascii is defined") };
    assert!(matches!(
        cx.coding_convert(system, source.view(), Some(from), &mut Pass::new(stop.clone())),
        Ok(Conversion::Stopped)
    ), "the press stops the first pass");
    assert!(matches!(cx.encode_or_refuse(system, &source, from, stop), Err(Fault::Error(why)) if why.contains("U+03B1")));
    Ok(())
}
