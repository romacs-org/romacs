//! `define-film`'s drawings (lisp/ui/romacs-film.el), read and held to the
//! limits of romacs-motion's films.
use super::{Fault, Leaf, Value};
use crate::Vm;
use romacs_motion::{Cell, Film, Frame, MAX_CELL, MAX_FRAMES, MAX_SAMPLES, Refusal};
use std::time::Duration;

fn refused(why: impl std::fmt::Display) -> Fault { Fault::Error(format!("Bad film: {why}")) }

/// The items of LIST, which can be of any length: refused as `TOO_MANY` says
/// past MAX of them, with no more read.
fn items(cx: &mut Leaf<'_>, list: Value, max: usize, too_many: impl std::fmt::Display) -> Result<Vec<Value>, Fault> {
    let (mut items, mut tail) = (vec![], list);
    while let Some((item, rest)) = cx.pair(tail) {
        if items.len() == max { return Err(refused(too_many)); }
        items.push(item);
        tail = rest;
    }
    if tail == Value::NIL { Ok(items) } else { Err(Fault::Wrong("listp", tail)) }
}

/// How much of its colour the sample drawn as DIGIT takes.
fn coverage(digit: u8) -> Option<u8> {
    let sixteenth = if digit == b' ' { 0 } else { char::from(digit).to_digit(16)? };
    u8::try_from(sixteenth * 17).ok()
}

/// The frame drawn as (MS ROW...), the AT-th, and the width and height of
/// its drawing in samples; BEFORE it are that many samples of its film.
fn frame(cx: &mut Leaf<'_>, at: usize, drawing: Value, before: usize) -> Result<(Frame, usize, usize), Fault> {
    let (ms, rows) = cx.pair(drawing).ok_or_else(|| Fault::Wrong("consp", drawing))?;
    let hold = ms.integer_value().and_then(|ms| u64::try_from(ms).ok()).ok_or_else(|| Fault::Wrong("natnump", ms))?;
    let rows = items(cx, rows, MAX_CELL.height as usize, format_args!("frame {at} has more than {} rows", MAX_CELL.height))?;
    if rows.is_empty() { return Err(refused(format_args!("frame {at} has no rows"))); }
    let (mut samples, mut width) = (vec![], None);
    for &row in &rows {
        let text = cx.string_ref(row).ok_or_else(|| Fault::Wrong("stringp", row))?;
        // Before they are read: rows and frames can share one long string.
        let total = before + samples.len() + text.bytes().len();
        if total > MAX_SAMPLES { return Err(refused(Refusal::Samples(total))); }
        // Every row counts, so that the limit ends every walk.
        if text.bytes().is_empty() { return Err(refused(format_args!("frame {at} has an empty row"))); }
        for &digit in text.bytes() {
            samples.push(coverage(digit).ok_or_else(|| refused(format_args!("frame {at} has a sample that is no hexadecimal digit or space")))?);
        }
        if *width.get_or_insert(text.bytes().len()) != text.bytes().len() {
            return Err(refused(format_args!("the rows of frame {at} are not equally long")));
        }
    }
    Ok((Frame { hold: Duration::from_millis(hold), samples }, width.unwrap_or(0), rows.len()))
}

/// The film of COMPILED, what `film_compile` made of a definition: none for
/// anything else.
pub(crate) fn read(vm: &Vm, compiled: Value) -> Option<Film> {
    // Any Lisp can put anything there: read no more than a film can have.
    let (parts, Value::NIL) = vm.conses().take_list::<Value>(compiled, 4 + MAX_FRAMES).ok()? else { return None };
    let ([columns, width, height, still], frames) = parts.split_first_chunk::<4>()?;
    let count = |value: &Value| value.integer_value().and_then(|count| u32::try_from(count).ok());
    let mut left = MAX_SAMPLES;
    let frames: Vec<Frame> = frames.iter().map(|&frame| {
        let (ms, samples) = vm.cons_pair_if(frame)?;
        let hold = Duration::from_millis(u64::try_from(ms.integer_value()?).ok()?);
        let samples = vm.str_view(samples).filter(|samples| !samples.multibyte)?.bytes;
        left = left.checked_sub(samples.len())?;
        Some(Frame { hold, samples: samples.to_vec() })
    }).collect::<Option<_>>()?;
    Film::new(count(columns)?, Cell { width: count(width)?, height: count(height)? }, &frames, count(still)? as usize).ok()
}

// The film of FRAMES, each (MS ROW...), drawn COLUMNS text columns wide
// and resting on frame STILL: (COLUMNS WIDTH HEIGHT STILL (MS . SAMPLES)...),
// WIDTH and HEIGHT the samples of one column and SAMPLES a unibyte string.
// Signals `error' for a film romacs-motion does not take.
defsubr! { name = "romacs--film-compile", gnu = "romacs:film", effect = Pure,
fn film_compile(cx, columns: Value, frames: Value, still: Value) {
    let count = |v: Value| v.integer_value().and_then(|n| u32::try_from(n).ok()).ok_or_else(|| Fault::Wrong("natnump", v));
    let (across, rest) = (count(columns)?, count(still)?);
    let (mut drawn, mut samples, mut shape) = (vec![], 0, None);
    for (at, drawing) in items(cx, frames, MAX_FRAMES, format_args!("it has more than {MAX_FRAMES} frames"))?.into_iter().enumerate() {
        let (frame, width, height) = frame(cx, at, drawing, samples)?;
        samples += frame.samples.len();
        if *shape.get_or_insert((width, height)) != (width, height) {
            return Err(refused(format_args!("frame {at} is not drawn as large as frame 0")));
        }
        drawn.push(frame);
    }
    let (width, height) = shape.unwrap_or((0, 0));
    if !u32::try_from(width).is_ok_and(|width| width.is_multiple_of(across.max(1))) {
        return Err(refused(format_args!("rows of {width} samples do not divide into {across} columns")));
    }
    let side = |samples: usize| u32::try_from(samples).unwrap_or(u32::MAX);
    let cell = Cell { width: side(width) / across.max(1), height: side(height) };
    Film::new(across, cell, &drawn, rest as usize).map_err(refused)?;
    let mut film = vec![columns, Value::integer(cell.width).map_err(Fault::Error)?, Value::integer(cell.height).map_err(Fault::Error)?, still];
    for frame in drawn {
        let hold = Value::integer(u64::try_from(frame.hold.as_millis()).unwrap_or(u64::MAX)).map_err(Fault::Error)?;
        let samples = cx.make_string(frame.samples, false);
        film.push(cx.cons(hold, samples));
    }
    Ok(cx.list(&film))
}}
