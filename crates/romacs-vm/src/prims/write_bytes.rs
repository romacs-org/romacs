//! The bytes a file write would put out, for a file this host cannot open.
//! The coding system is chosen, and the text checked and encoded, by the code
//! `write-region` runs.
use super::{Leaf, Next, Step, Value, write_coding as w};

// (romacs--write-region-bytes START END FILENAME &optional APPEND VISIT LOCKNAME):
// the unibyte string that `write-region' with these arguments would write to
// FILENAME. It sets `last-coding-system-used' and signals the errors that
// `write-region' does, such as for a character the coding system lacks. With
// START nil the text is the whole buffer, which the caller widens first.
defsubr! { name = "romacs--write-region-bytes", gnu = "romacs:files", effect = Global,
fn write_region_bytes(cx, start: Value, end: Value, filename: Value; optional append: Value, visit: Value, lockname: Value) -> Next {
    let r = w::registers(cx, &[start, end, filename, append, visit, lockname], w::BYTES)?;
    w::choose(cx, r)
}}

/// The rest of it once the coding system R[VAL] is chosen.
pub(super) fn chosen(cx: &mut Leaf<'_>, r: &[Value]) -> Next {
    super::fileio::check_chosen(cx, r)?;
    let bytes = cx.quittable(|cx| cx.fileio_region_bytes(r[w::START], r[w::END], r[w::VAL]))?;
    Ok(Step::Done(cx.make_string(bytes, false)))
}
