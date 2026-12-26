//! `define-film`'s drawings (lisp/ui/romacs-film.el), read and held to the
//! limits of romacs-motion's films.
use super::{Fault, Leaf, Value};
use crate::Vm;
use romacs_motion::{Cell, Film, Frame, MAX_CELL, MAX_FRAMES, MAX_POINTS, MAX_SAMPLES, Point, Refusal, Sketch, Stroke};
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

/// The frames of a compiled film: how long each is held, and its bytes.
type Compiled = Vec<(Duration, Vec<u8>)>;

/// The milliseconds a frame DRAWING is held, and the rest of it.
fn held(cx: &mut Leaf<'_>, drawing: Value) -> Result<(Duration, Value), Fault> {
    let (ms, rest) = cx.pair(drawing).ok_or_else(|| Fault::Wrong("consp", drawing))?;
    let hold = ms.integer_value().and_then(|ms| u64::try_from(ms).ok()).ok_or_else(|| Fault::Wrong("natnump", ms))?;
    Ok((Duration::from_millis(hold), rest))
}

/// The stroke drawn as (CLEAR (X Y BREADTH INK)...) in frame AT; BEFORE it
/// are that many points of its film.
fn stroke(cx: &mut Leaf<'_>, at: usize, drawing: Value, before: usize) -> Result<Stroke, Fault> {
    let (clear, places) = cx.pair(drawing).ok_or_else(|| Fault::Wrong("consp", drawing))?;
    let places = items(cx, places, MAX_POINTS - before, Refusal::Points(MAX_POINTS + 1))?;
    let points = places.into_iter().map(|place| {
        let numbers = items(cx, place, 4, format_args!("frame {at} has a point of more than X, Y, breadth and ink"))?;
        let numbers: Vec<f64> = numbers.into_iter().map(|number| Ok(cx.number(number)?.to_f64())).collect::<Result<_, Fault>>()?;
        let point = <[f64; 4]>::try_from(numbers).ok().and_then(Point::new);
        point.ok_or_else(|| refused(format_args!("frame {at} has a point that is not X, Y, breadth and ink within a film")))
    }).collect::<Result<Vec<_>, _>>()?;
    let clear = cx.number(clear)?.to_f64();
    Stroke::new(clear, points).ok_or_else(|| refused(format_args!("frame {at} has a stroke with no point, or clearing not 0 to 1 columns")))
}

/// The film of DRAWINGS in strokes, each (MS STROKE...).
fn sketched(cx: &mut Leaf<'_>, columns: u32, drawings: Vec<Value>, still: usize) -> Result<Compiled, Fault> {
    let (mut sketches, mut points) = (vec![], 0);
    for (at, drawing) in drawings.into_iter().enumerate() {
        let (hold, strokes) = held(cx, drawing)?;
        // A stroke has a point, so there are no more of them than points.
        let strokes = items(cx, strokes, MAX_POINTS, Refusal::Points(MAX_POINTS + 1))?.into_iter().map(|drawing| {
            let stroke = stroke(cx, at, drawing, points)?;
            points += stroke.points();
            Ok(stroke)
        }).collect::<Result<Vec<_>, Fault>>()?;
        sketches.push(Sketch { hold, strokes });
    }
    Film::sketched(columns, sketches.clone(), still).map_err(refused)?;
    Ok(sketches.into_iter().map(|Sketch { hold, strokes }| {
        let mut bytes = vec![];
        for stroke in strokes { stroke.write(&mut bytes); }
        (hold, bytes)
    }).collect())
}

/// Whether DRAWING, a frame's, is in strokes: none has no rows to be read.
fn in_strokes(cx: &mut Leaf<'_>, drawing: Value) -> bool {
    let first = cx.pair(drawing).and_then(|(_, rest)| cx.pair(rest));
    first.is_some_and(|(first, _)| cx.pair(first).is_some())
}

/// The frame drawn as (MS ROW...), the AT-th, and the width and height of
/// its drawing in samples; BEFORE it are that many samples of its film.
fn frame(cx: &mut Leaf<'_>, at: usize, drawing: Value, before: usize) -> Result<(Frame, usize, usize), Fault> {
    let (hold, rows) = held(cx, drawing)?;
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
    Ok((Frame { hold, samples }, width.unwrap_or(0), rows.len()))
}

/// The film of COMPILED, what `film_compile` made of a definition: none for
/// anything else.
pub(crate) fn read(vm: &Vm, compiled: Value) -> Option<Film> {
    // Any Lisp can put anything there: read no more than a film can have.
    let (parts, Value::NIL) = vm.conses().take_list::<Value>(compiled, 4 + MAX_FRAMES).ok()? else { return None };
    let ([columns, width, height, still], frames) = parts.split_first_chunk::<4>()?;
    let count = |value: &Value| value.integer_value().and_then(|count| u32::try_from(count).ok());
    let (columns, cell, still) = (count(columns)?, Cell { width: count(width)?, height: count(height)? }, count(still)? as usize);
    let mut left = MAX_BYTES;
    let frames = frames.iter().map(|&frame| {
        let (ms, bytes) = vm.cons_pair_if(frame)?;
        let hold = Duration::from_millis(u64::try_from(ms.integer_value()?).ok()?);
        let bytes = vm.str_view(bytes).filter(|bytes| !bytes.multibyte)?.bytes;
        left = left.checked_sub(bytes.len())?;
        Some((hold, bytes))
    });
    if cell == STROKES {
        let sketches = frames.map(|frame| frame.and_then(|(hold, bytes)| Some(Sketch { hold, strokes: Stroke::read(bytes)? }))).collect::<Option<_>>()?;
        return Film::sketched(columns, sketches, still).ok();
    }
    let frames: Vec<_> = frames.map(|frame| frame.map(|(hold, bytes)| Frame { hold, samples: bytes.to_vec() })).collect::<Option<_>>()?;
    Film::new(columns, cell, &frames, still).ok()
}

/// The size of a column that says its film's frames are strokes, not samples.
const STROKES: Cell = Cell { width: 0, height: 0 };
/// More than a film's frames of either kind take.
const MAX_BYTES: usize = MAX_SAMPLES;

/// The film of DRAWINGS in rows, each (MS ROW...), COLUMNS wide: the samples
/// in a column, and each frame's.
fn sampled(cx: &mut Leaf<'_>, columns: u32, drawings: Vec<Value>, still: usize) -> Result<(Cell, Compiled), Fault> {
    let (mut drawn, mut samples, mut shape) = (vec![], 0, None);
    for (at, drawing) in drawings.into_iter().enumerate() {
        let (frame, width, height) = frame(cx, at, drawing, samples)?;
        samples += frame.samples.len();
        if *shape.get_or_insert((width, height)) != (width, height) {
            return Err(refused(format_args!("frame {at} is not drawn as large as frame 0")));
        }
        drawn.push(frame);
    }
    let (width, height) = shape.unwrap_or((0, 0));
    if !u32::try_from(width).is_ok_and(|width| width.is_multiple_of(columns.max(1))) {
        return Err(refused(format_args!("rows of {width} samples do not divide into {columns} columns")));
    }
    let side = |samples: usize| u32::try_from(samples).unwrap_or(u32::MAX);
    let cell = Cell { width: side(width) / columns.max(1), height: side(height) };
    Film::new(columns, cell, &drawn, still).map_err(refused)?;
    Ok((cell, drawn.into_iter().map(|Frame { hold, samples }| (hold, samples)).collect()))
}

// The film of FRAMES, each (MS ROW...) or (MS STROKE...), drawn COLUMNS text
// columns wide and resting on frame STILL: (COLUMNS WIDTH HEIGHT STILL
// (MS . BYTES)...).  WIDTH and HEIGHT are the samples of one column and BYTES
// a unibyte string of them, or both are 0 and BYTES are strokes.
// Signals `error' for a film romacs-motion does not take.
defsubr! { name = "romacs--film-compile", gnu = "romacs:film", effect = Pure,
fn film_compile(cx, columns: Value, frames: Value, still: Value) {
    let count = |v: Value| v.integer_value().and_then(|n| u32::try_from(n).ok()).ok_or_else(|| Fault::Wrong("natnump", v));
    let (across, rest) = (count(columns)?, count(still)? as usize);
    let drawings = items(cx, frames, MAX_FRAMES, format_args!("it has more than {MAX_FRAMES} frames"))?;
    let (cell, drawn) = if drawings.iter().any(|&drawing| in_strokes(cx, drawing)) {
        (STROKES, sketched(cx, across, drawings, rest)?)
    } else {
        sampled(cx, across, drawings, rest)?
    };
    let mut film = vec![columns, Value::integer(cell.width).map_err(Fault::Error)?, Value::integer(cell.height).map_err(Fault::Error)?, still];
    for (hold, bytes) in drawn {
        let hold = Value::integer(u64::try_from(hold.as_millis()).unwrap_or(u64::MAX)).map_err(Fault::Error)?;
        let bytes = cx.make_string(bytes, false);
        film.push(cx.cons(hold, bytes));
    }
    Ok(cx.list(&film))
}}
