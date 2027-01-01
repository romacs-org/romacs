//! A REPLACE read of `insert-file-contents`: the file decoded, then only the
//! text that differs from the buffer's deleted and inserted again. A reread
//! that turns text into bytes, or bytes into text, replaces all of it.
use super::insdel::with_half;
use super::buffer_state::barf_if_read_only;
use super::insert_coding::{
    BYTES, CODING, MIDDLE, POINT, PREPARED, RESUME_REPLACE, SWITCH, VISIT, count, decode, has, insert_decoded, prepare,
};
use super::{Fault, Leaf, Next, Step, Then, Value, checked_fixnum};

/// fileio.c:4684-4880, REPLACE of a non-empty accessible region: the
/// whole file decoded, then only the text between its longest common
/// head and tail with the buffer (on character boundaries) is replaced,
/// so markers in the unchanged parts stay. The deletion and the middle's
/// insertion are ordinary changes with their hooks; point is preserved as
/// a marker and restored at the end (`restore_point_unwind`, not on a
/// non-local exit).
pub(super) fn replace(cx: &mut Leaf<'_>, r: Vec<Value>) -> Next {
    let multibyte = !cx.buffer_shape()?.unibyte;
    let as_read = if multibyte && count(&r) > 0 { super::fileio_stream::text_as_read(cx, r[BYTES], r[CODING])? } else { None };
    let (new, name) = match as_read {
        Some(read) => read,
        None => replacement(cx, &r, multibyte)?,
    };
    let (_, begv, zv) = cx.point_extent()?;
    let old = cx.region_text(begv, zv)?;
    let old = cx.string_view(old)?.bytes().to_vec();
    let (start, end, middle) = common_ends(&old, &new, multibyte);
    let chars = |bytes: &[u8]| {
        let n = if multibyte { bytes.iter().filter(|&&b| b & 0xc0 != 0x80).count() } else { bytes.len() };
        i64::try_from(n).map_err(|_| Fault::Error("Buffer too large".into()))
    };
    let from = begv + chars(&old[..start])?;
    let to = from + chars(&old[start..end])?;
    // NEW is in the buffer's representation by now, raw bytes included.
    let middle = cx.make_string(new[middle].to_vec(), multibyte);
    replace_text(cx, r, from, to, (middle, name))
}

/// A visiting REPLACE that leaves the buffer in its other representation.
/// The file is decoded first and every refusal comes before the first
/// change. Then all the text goes, the empty buffer switches, and the new
/// text is inserted, each with the hooks of an ordinary change.
pub(super) fn switch(cx: &mut Leaf<'_>, r: Vec<Value>) -> Next {
    // First, so that a refused switch costs no decoding.
    refuse_switch(cx)?;
    let decoded = match decode(cx, &r)? {
        Some(decoded) => decoded,
        None => (cx.byte_string(&[]), r[CODING]),
    };
    let (_, begv, zv) = cx.point_extent()?;
    replace_text(cx, r, begv, zv, decoded)
}

/// Refuse a switch that `delete-region` or `set-buffer-multibyte` would
/// refuse halfway.
fn refuse_switch(cx: &mut Leaf<'_>) -> std::result::Result<(), Fault> {
    cx.fileio_refuse_shared().map_err(|_| {
        Fault::Error("Cannot reread this file as bytes while another buffer shares its text".into())
    })?;
    let shape = cx.buffer_shape()?;
    if shape.begv != 1 || shape.zv != shape.z {
        return Err(Fault::Error("Cannot switch a narrowed buffer between text and bytes".into()));
    }
    barf_if_read_only(cx, Value::expect_fixnum(1))
}

/// Replace FROM..TO with the decoded text MIDDLE, read by NAME.
fn replace_text(cx: &mut Leaf<'_>, mut r: Vec<Value>, from: i64, to: i64, (middle, name): (Value, Value)) -> Next {
    let marker = cx.editor_point_marker()?;
    let point = checked_fixnum(cx.point_char()?)?;
    r[POINT] = cx.list(&[marker, point, checked_fixnum(to)?]);
    r[MIDDLE] = cx.cons(checked_fixnum(from)?, middle);
    r[CODING] = name;
    r[PREPARED] = checked_fixnum(RESUME_REPLACE)?;
    if r[VISIT] == Value::NIL { replace_delete(cx, Value::NIL, &r) } else { with_half(cx, &r, replace_delete) }
}

/// The read bytes decoded, in the representation of a MULTIBYTE buffer or
/// not, and the coding system that decoded them.
fn replacement(cx: &mut Leaf<'_>, r: &[Value], multibyte: bool) -> std::result::Result<(Vec<u8>, Value), Fault> {
    let Some((text, name)) = decode(cx, r)? else { return Ok((Vec::new(), r[CODING])) };
    let view = cx.string_view(text)?;
    // A unibyte decoding (no-conversion) into a multibyte buffer is
    // inserted as insert_from_string does, bytes above 127 as raw bytes.
    let new = if multibyte && !view.is_multibyte() { crate::text::octets_to_multibyte(view.bytes()) } else { view.bytes().to_vec() };
    Ok((new, name))
}

/// fileio.c:4828-4833: a visiting REPLACE of the whole buffer deletes, and
/// inserts, with `buffer-file-name' bound to nil (`romacs--unvisited'):
/// around the deletion, and the insertion's before and after entries.
pub(super) fn unvisited(cx: &mut Leaf<'_>, r: &[Value]) -> std::result::Result<bool, Fault> {
    let shape = cx.buffer_shape()?;
    Ok(r[VISIT] != Value::NIL && shape.begv == 1 && shape.zv == shape.z)
}

/// Call FUNCTION on its arguments through `romacs--unvisited`, which a
/// visiting REPLACE installed before its deletion, then THEN with R.
pub(super) fn unvisited_call(cx: &mut Leaf<'_>, function_and_args: &[Value], then: Then, r: &[Value]) -> Next {
    Ok(Step::Call { f: cx.intern("romacs--unvisited"), args: function_and_args.to_vec(), then, saved: r.to_vec() })
}

/// The deletion of a REPLACE's old middle: FROM from MIDDLE's register,
/// TO the last of POINT's (MARKER POINT TO).
fn replace_delete(cx: &mut Leaf<'_>, _: Value, r: &[Value]) -> Next {
    let (from, _) = cx.pair(r[MIDDLE]).expect("replace middle register");
    let to = cx.pair(r[POINT]).and_then(|(_, rest)| cx.pair(rest)).and_then(|(_, rest)| cx.pair(rest))
        .map(|(to, _)| to).expect("replace end register");
    let delete = cx.intern("delete-region");
    let then: Then = if has(r, SWITCH) { switch_empty } else { replace_deleted };
    if unvisited(cx, r)? { return unvisited_call(cx, &[delete, from, to], then, r); }
    Ok(Step::Call { f: delete, args: vec![from, to], then, saved: r.to_vec() })
}

/// The old text is gone: its buffer takes the new text's representation.
fn switch_empty(cx: &mut Leaf<'_>, _: Value, r: &[Value]) -> Next {
    let to_text = Value::from_bool(cx.buffer_shape()?.unibyte);
    Ok(Step::Call { f: cx.intern("set-buffer-multibyte"), args: vec![to_text], then: switched, saved: r.to_vec() })
}

/// Undo of the other representation's text would put the wrong characters
/// back, so the history starts again here.
fn switched(cx: &mut Leaf<'_>, value: Value, r: &[Value]) -> Next {
    forget_undo(cx)?;
    replace_deleted(cx, value, r)
}

/// Start the undo history again, unless undo is off.
pub(super) fn forget_undo(cx: &mut Leaf<'_>) -> std::result::Result<(), Fault> {
    if cx.variable_or_nil("buffer-undo-list")? != Value::TRUE { cx.bset("buffer-undo-list", Value::NIL)?; }
    Ok(())
}

fn replace_deleted(cx: &mut Leaf<'_>, _: Value, saved: &[Value]) -> Next {
    let r = saved.to_vec();
    let (from, middle) = cx.pair(r[MIDDLE]).expect("replace middle register");
    if cx.string_chars(middle) == Some(0) { return insert_decoded(cx, r, None); }
    // The middle goes where the old one was (SET_PT_BOTH (temp, ...)); its
    // insertion is checked there, after the deletion, as insert_from_buffer's
    // prepare_to_modify_buffer checks it.
    cx.goto_char_position(from.integer_value().expect("replace position"))?;
    let inhibit = cx.variable_or_nil("inhibit-read-only")?;
    if let Err(refusal) = cx.fileio_check_insertion(inhibit) {
        restore_point(cx, &r)?;
        return Err(refusal);
    }
    prepare(cx, r, RESUME_REPLACE)
}

/// `restore_point_unwind` for a REPLACE: point back from its marker.
pub(super) fn restore_point(cx: &mut Leaf<'_>, r: &[Value]) -> std::result::Result<(), Fault> {
    if let Some((marker, _)) = cx.pair(r[POINT]) {
        if let Some(point) = cx.marker_position(marker) { cx.goto_char_position(point)?; }
        cx.release_watch(marker)?;
    }
    Ok(())
}

/// The byte ranges of OLD and NEW that differ, as fileio.c:4758-4805
/// computes them: the common head, the common tail not overlapping it in
/// either text, both widened to character boundaries in a multibyte
/// buffer. Returns OLD's START..END and NEW's middle.
fn common_ends(old: &[u8], new: &[u8], multibyte: bool) -> (usize, usize, std::ops::Range<usize>) {
    let head = |b: u8| !multibyte || b & 0xc0 != 0x80;
    let mut start = old.iter().zip(new).take_while(|(a, b)| a == b).count();
    if start == new.len() { return (start, old.len(), start..start); }
    while start > 0 && start < old.len() && !head(old[start]) { start -= 1; }
    let limit = start.max(new.len().saturating_sub(old.len() - start));
    let (mut end, mut at) = (old.len(), new.len());
    while limit < at && old[end - 1] == new[at - 1] { end -= 1; at -= 1; }
    while end < old.len() && !head(old[end]) { end += 1; }
    (start, end, start..new.len() - (old.len() - end))
}

#[expect(clippy::cast_possible_truncation,
    reason = "GNU restore_window_points computes in double and truncates after adding the prefix")]
fn relative_point(from: i64, oldend: i64, oldpos: i64, inserted: usize) -> i64 {
    let growth = inserted as f64 / (oldend - from) as f64;
    (from as f64 + growth * (oldpos - from) as f64) as i64
}

/// `restore_window_points` (fileio.c:4005) for point, after a REPLACE that
/// inserted text: a point that was inside the replaced text keeps its
/// relative distance into the new text (bug#19161).
pub(super) fn spread_point(cx: &mut Leaf<'_>, r: &mut [Value]) -> std::result::Result<(), Fault> {
    let (Some((marker, tail)), Some((from, middle))) = (cx.pair(r[POINT]), cx.pair(r[MIDDLE])) else { return Ok(()) };
    let inserted = cx.string_chars(middle).unwrap_or(0);
    let (oldpos, rest) = cx.pair(tail).expect("point register");
    let (oldend, _) = cx.pair(rest).expect("point register");
    let (from, oldpos, oldend) = (from.integer_value().unwrap(), oldpos.integer_value().unwrap(), oldend.integer_value().unwrap());
    if inserted == 0 || oldpos <= from || oldpos > oldend { return Ok(()); }
    let newpos = relative_point(from, oldend, oldpos, inserted);
    cx.release_watch(marker)?;
    let marker = cx.editor_position_marker(newpos)?;
    r[POINT] = cx.cons(marker, tail);
    Ok(())
}
