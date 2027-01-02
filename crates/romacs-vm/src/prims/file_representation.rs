//! Which coding system reads a visited file, and whether its buffer then
//! holds text or bytes. Bytes no Unicode text can hold are never guessed at:
//! a file nothing names a coding system for opens as its own bytes.
use super::write_coding::{coding_type, eol_of, need, subsidiary};
use super::{Fault, Kind, Leaf, Value};
use romacs_core::file_encoding::{ByteReason, FileText, Signature};

/// What a buffer's characters are.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Representation {
    Text,
    Bytes,
}

/// The coding system to read a visited file with, and why when the file
/// could not be read as text.
pub(super) struct Resolved {
    pub coding: Value,
    pub reason: Option<ByteReason>,
}

/// The representation a read leaves its buffer in, from the resolved coding
/// system alone: whether it is `:for-unibyte`, and whether it is of a
/// raw-text type, which only says how line ends are read.
#[expect(clippy::fn_params_excessive_bools, reason = "the two read arguments and two coding attributes vary on their own")]
pub(super) fn target(visit: bool, replace: bool, current: Representation, for_unibyte: bool, raw_type: bool) -> Representation {
    let made_bytes = !replace && current == Representation::Bytes;
    if !visit || made_bytes {
        current
    } else if for_unibyte {
        Representation::Bytes
    } else if raw_type {
        current
    } else {
        Representation::Text
    }
}

/// Settle CODING, a visit's candidate, by the file's BYTES, nil for a file
/// not found. OVERRIDDEN: `coding-system-for-read` gave it, so the file is
/// read as asked. Err names a coding system whose define form must be
/// evaluated first.
pub(super) fn resolve_visit(
    cx: &mut Leaf<'_>, bytes: Value, coding: Value, overridden: bool,
) -> std::result::Result<std::result::Result<Resolved, Value>, Fault> {
    let kept = Ok(Ok(Resolved { coding, reason: None }));
    if bytes == Value::NIL { return kept; }
    let spec = match need(cx, coding)? { Ok(spec) => spec, Err(name) => return Ok(Err(name)) };
    let attrs = cx.vector_get(spec, Value::expect_fixnum(0))?;
    let undecided = coding_type(cx, spec)? == cx.intern("undecided");
    if overridden {
        if !undecided { return kept; }
        let sample = cx.file_chunks_sample(bytes, None)?;
        let coding = cx.quittable(|cx| cx.coding_detect_file(&sample, coding))?;
        return Ok(Ok(Resolved { coding, reason: None }));
    }
    let classify = undecided
        || (signature_type(cx, spec, attrs)? && Signature::of(&cx.file_prefix(bytes, 3)?).is_some());
    if !classify {
        return kept;
    }
    let (inhibit_nul, _) = cx.coding_detection_inhibitors(attrs)?;
    let Some(text) = cx.quittable(|cx| cx.file_text(bytes, undecided && !inhibit_nul))? else { return kept };
    let (name, reason) = match text {
        FileText::Ascii => return kept,
        FileText::Utf8 => ("utf-8", None),
        FileText::Signed(Signature::Utf8) => ("utf-8-with-signature", None),
        FileText::Signed(Signature::Utf16Le) => ("utf-16le-with-signature", None),
        FileText::Signed(Signature::Utf16Be) => ("utf-16be-with-signature", None),
        FileText::Bytes(reason) => ("no-conversion", Some(reason)),
    };
    Ok(named(cx, name, spec)?.map(|found| Resolved { coding: found.unwrap_or(coding), reason }))
}

/// Whether the system of SPEC reads or looks for a byte order mark.
fn signature_type(cx: &mut Leaf<'_>, spec: Value, attrs: Value) -> std::result::Result<bool, Fault> {
    let kind = coding_type(cx, spec)?;
    Ok((kind == cx.intern("utf-8") || kind == cx.intern("utf-16"))
        && cx.vector_get(attrs, Value::expect_fixnum(24))? != Value::NIL)
}

/// The system NAME with the line ends the system of ASKED, a spec, fixes.
/// Ok(None) before mule-conf.el has defined NAME, Err as `need` answers.
fn named(cx: &mut Leaf<'_>, name: &str, asked: Value) -> std::result::Result<std::result::Result<Option<Value>, Value>, Fault> {
    let name = cx.intern(name);
    if cx.coding_p(name)? == Value::NIL { return Ok(Ok(None)); }
    let spec = match need(cx, name)? { Ok(spec) => spec, Err(name) => return Ok(Err(name)) };
    let (eols, eol) = (eol_of(cx, spec)?, eol_of(cx, asked)?);
    if cx.kind(eols) != Kind::Vector || cx.kind(eol) == Kind::Vector { return Ok(Ok(Some(name))); }
    Ok(Ok(Some(subsidiary(cx, eols, eol)?.unwrap_or(name))))
}

/// Attributes of CODING `target` asks for: `:for-unibyte`, and a raw-text type.
pub(super) fn byte_attributes(cx: &mut Leaf<'_>, coding: Value) -> std::result::Result<(bool, bool), Fault> {
    let spec = cx.coding_spec(coding)?;
    let attrs = cx.vector_get(spec, Value::expect_fixnum(0))?;
    let for_unibyte = cx.vector_get(attrs, Value::expect_fixnum(12))? != Value::NIL;
    Ok((for_unibyte, coding_type(cx, spec)? == cx.intern("raw-text")))
}

/// What a visit that fell back to bytes for REASON tells the user.
pub(super) fn notice(reason: ByteReason) -> &'static str {
    match reason {
        ByteReason::Nul => "File has null bytes, so it is shown as bytes; to decode it use `revert-buffer-with-coding-system'",
        ByteReason::Malformed => "File is not valid UTF-8 or UTF-16, so it is shown as bytes; to decode it use `revert-buffer-with-coding-system'",
    }
}

#[cfg(test)]
mod tests {
    use super::Representation::{Bytes, Text};
    use super::target;

    /// Every combination: (VISIT, REPLACE, FOR-UNIBYTE, RAW-TYPE), then the
    /// result for a buffer of text and for one of bytes.
    #[test]
    fn target_follows_the_coding_of_a_visit_only() {
        let rows = [
            ((true, false, true, true), (Bytes, Bytes)),
            ((true, false, true, false), (Bytes, Bytes)),
            ((true, false, false, true), (Text, Bytes)),
            ((true, false, false, false), (Text, Bytes)),
            ((true, true, true, true), (Bytes, Bytes)),
            ((true, true, true, false), (Bytes, Bytes)),
            ((true, true, false, true), (Text, Bytes)),
            ((true, true, false, false), (Text, Text)),
        ];
        for ((visit, replace, for_unibyte, raw_type), (from_text, from_bytes)) in rows {
            assert_eq!(target(visit, replace, Text, for_unibyte, raw_type), from_text, "{replace} {for_unibyte} {raw_type}");
            assert_eq!(target(visit, replace, Bytes, for_unibyte, raw_type), from_bytes, "{replace} {for_unibyte} {raw_type}");
            for current in [Text, Bytes] {
                assert_eq!(target(false, replace, current, for_unibyte, raw_type), current, "{replace} {for_unibyte} {raw_type}");
            }
        }
    }
}
